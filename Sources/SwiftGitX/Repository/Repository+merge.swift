//
//  Repository+merge.swift
//  SwiftGitX
//
//  Fast-forward pull + ahead/behind graph computation.
//  Added to support PHPDevKit's git pull feature since the upstream SwiftGitX
//  library has merge marked TODO.
//

import libgit2
import Foundation

extension Repository {

    // MARK: - Pull (fetch + fast-forward merge)

    /// Fetches from the remote and fast-forwards the current branch if possible.
    ///
    /// - Parameters:
    ///   - remote: The remote to pull from. Defaults to the upstream of the
    ///     current branch, then "origin".
    ///   - callbacks: Credentials and progress callbacks for the fetch.
    ///
    /// The commit merged is the current branch's upstream after the fetch
    /// (see ``incomingCommitOID(remoteName:)``), not the first line of FETCH_HEAD,
    /// which can belong to another branch.
    ///
    /// - Throws: `SwiftGitXError` with code `.nonFastForward` when a non-fast-forward
    ///   merge would be required (diverged histories). Throws other codes for network
    ///   or reference errors.
    public func pull(remote: Remote? = nil, callbacks: RemoteCallbacks = .none) async throws(SwiftGitXError) {
        // ── Step 1: fetch ────────────────────────────────────────────────────
        try await fetch(remote: remote, callbacks: callbacks)

        // ── Step 2: find the incoming commit ─────────────────────────────────
        let remoteName = remote?.name ?? (try? branch.current.remote)?.name
        guard let incoming = incomingCommitOID(remoteName: remoteName) else {
            throw SwiftGitXError(code: .notFound, category: .fetchHead,
                                 message: "Could not find the remote branch to merge after fetch.")
        }
        var rawOID = incoming.raw

        // ── Step 3: create annotated commit for merge analysis ───────────────
        let annotatedCommit: OpaquePointer = try git(operation: .fetch) {
            var ptr: OpaquePointer?
            let status = git_annotated_commit_lookup(&ptr, pointer, &rawOID)
            return (ptr, status)
        }
        defer { git_annotated_commit_free(annotatedCommit) }

        // ── Step 4: merge analysis ───────────────────────────────────────────
        var analysis   = GIT_MERGE_ANALYSIS_NONE
        var preference = GIT_MERGE_PREFERENCE_NONE

        // git_merge_analysis expects UnsafeMutablePointer<OpaquePointer?>.
        // Wrap in Optional so the pointer type matches const git_annotated_commit **.
        var theirHead: OpaquePointer? = annotatedCommit
        let analysisStatus = withUnsafeMutablePointer(to: &theirHead) { ptr in
            git_merge_analysis(&analysis, &preference, pointer, ptr, 1)
        }
        guard analysisStatus == 0 else {
            throw SwiftGitXError(code: .error, category: .merge,
                                 message: "Merge analysis failed.")
        }

        // ── Step 5: act on analysis result ───────────────────────────────────
        if analysis.rawValue & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue != 0 {
            // Nothing to do — local branch is already at or ahead of remote.
            return
        }

        let isUnborn = analysis.rawValue & GIT_MERGE_ANALYSIS_UNBORN.rawValue != 0
        guard isUnborn || analysis.rawValue & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue != 0 else {
            // Diverged histories: a true merge commit would be needed.
            throw SwiftGitXError(
                code: .nonFastForward, category: .merge,
                message: "Your branch and the remote have diverged; a merge is needed. " +
                         "Push or reset your local commits, then pull again.")
        }

        // ── Fast-forward ─────────────────────────────────────────────────────

        // 5a. Checkout the commit tree using GIT_CHECKOUT_SAFE so that locally
        //     modified files that are NOT part of the incoming diff are preserved.
        let commitPtr = try ObjectFactory.lookupObjectPointer(
            oid: rawOID,
            type: GIT_OBJECT_COMMIT,
            repositoryPointer: pointer
        )
        defer { git_object_free(commitPtr) }

        var checkoutOpts = git_checkout_options()
        git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        checkoutOpts.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue

        try git(operation: .checkout) {
            git_checkout_tree(pointer, commitPtr, &checkoutOpts)
        }

        // 5b. Advance the current branch (git_checkout_tree only updates the
        //     working tree + index, not HEAD).
        try moveCurrentBranch(to: incoming, message: "pull: Fast-forward")
    }

    // MARK: - Incoming commit

    /// The commit a pull of the current branch merges, after a fetch:
    /// 1. the configured upstream of the current branch;
    /// 2. otherwise `refs/remotes/<remoteName or origin>/<branch>`;
    /// 3. otherwise the FETCH_HEAD entry marked for merge.
    ///
    /// Returns `nil` if none of these exist.
    public func incomingCommitOID(remoteName: String? = nil) -> OID? {
        guard let branchRef = currentBranchReferenceName() else { return fetchHeadOID() }

        // 1. Configured upstream (only resolvable when the branch exists).
        var localRef: OpaquePointer?
        if git_reference_lookup(&localRef, pointer, branchRef) == 0, let localRef {
            defer { git_reference_free(localRef) }
            var upstream: OpaquePointer?
            if git_branch_upstream(&upstream, localRef) == 0, let upstream {
                defer { git_reference_free(upstream) }
                var resolved: OpaquePointer?
                if git_reference_resolve(&resolved, upstream) == 0, let resolved {
                    defer { git_reference_free(resolved) }
                    if let target = git_reference_target(resolved) {
                        return OID(raw: target.pointee)
                    }
                }
            }
        }

        // 2. Remote-tracking branch with the same name.
        let shortName = branchRef.hasPrefix("refs/heads/")
            ? String(branchRef.dropFirst("refs/heads/".count)) : branchRef
        var oid = git_oid()
        if git_reference_name_to_id(&oid, pointer, "refs/remotes/\(remoteName ?? "origin")/\(shortName)") == 0 {
            return OID(raw: oid)
        }

        // 3. FETCH_HEAD.
        return fetchHeadOID()
    }

    /// The full name of the branch HEAD points to (e.g. `refs/heads/main`),
    /// including an unborn branch. `nil` when HEAD is detached.
    private func currentBranchReferenceName() -> String? {
        var head: OpaquePointer?
        guard git_reference_lookup(&head, pointer, "HEAD") == 0, let head else { return nil }
        defer { git_reference_free(head) }
        guard git_reference_type(head) == GIT_REFERENCE_SYMBOLIC,
              let target = git_reference_symbolic_target(head) else { return nil }
        return String(cString: target)
    }

    /// Points the current branch at `oid`, creating it if it is unborn.
    private func moveCurrentBranch(to oid: OID, message: String) throws(SwiftGitXError) {
        guard let branchRef = currentBranchReferenceName() else {
            throw SwiftGitXError(code: .notFound, category: .reference,
                                 message: "HEAD is detached; switch to a branch before pulling.")
        }
        var raw = oid.raw
        var updated: OpaquePointer?
        try git(operation: .checkout) {
            git_reference_create(&updated, pointer, branchRef, &raw, 1, message)
        }
        if let updated { git_reference_free(updated) }
    }

    // MARK: - Fetch Head OID

    /// Returns the OID recorded in `.git/FETCH_HEAD` after a fetch, or `nil` if unavailable.
    /// Prefers the entry marked for merge over `not-for-merge` entries.
    public func fetchHeadOID() -> OID? {
        guard let workDir = try? workingDirectory else { return nil }
        let url = workDir.appendingPathComponent(".git/FETCH_HEAD")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = content.split(separator: "\n")
        let line = lines.first { !$0.contains("\tnot-for-merge\t") } ?? lines.first
        guard let oidHex = line?.split(separator: "\t").first.map(String.init),
              oidHex.count == 40 else { return nil }
        return try? OID(hex: oidHex)
    }

    // MARK: - Force Fast-Forward (used after conflict resolution)

    /// Fast-forwards HEAD to `targetOID` using `GIT_CHECKOUT_FORCE`.
    ///
    /// Call this after conflict resolution: the caller has pre-written the "theirs"
    /// blob for each conflicting file so those files no longer block checkout, then
    /// writes the merged result on top once HEAD is advanced.
    public func forceFastForward(to targetOID: OID) throws(SwiftGitXError) {
        let commitPtr = try ObjectFactory.lookupObjectPointer(
            oid: targetOID.raw,
            type: GIT_OBJECT_COMMIT,
            repositoryPointer: pointer
        )
        defer { git_object_free(commitPtr) }

        var checkoutOpts = git_checkout_options()
        git_checkout_options_init(&checkoutOpts, UInt32(GIT_CHECKOUT_OPTIONS_VERSION))
        checkoutOpts.checkout_strategy = GIT_CHECKOUT_FORCE.rawValue

        try git(operation: .checkout) {
            git_checkout_tree(pointer, commitPtr, &checkoutOpts)
        }

        try moveCurrentBranch(to: targetOID, message: "pull: Fast-forward (conflict resolved)")
    }

    // MARK: - Ahead / Behind

    /// Returns how many commits the current branch is ahead of and behind its
    /// upstream (remote tracking) branch.
    ///
    /// Returns `(0, 0)` when there is no upstream configured or the repository
    /// is empty.
    public func aheadBehind() -> (ahead: Int, behind: Int) {
        // Get the HEAD reference (resolves to the current branch tip).
        var headRefPtr: OpaquePointer?
        guard git_repository_head(&headRefPtr, pointer) == 0,
              let headRef = headRefPtr else { return (0, 0) }
        defer { git_reference_free(headRef) }

        // Resolve HEAD to its target OID.
        guard let localOIDPtr = git_reference_target(headRef) else { return (0, 0) }
        let localOID = localOIDPtr.pointee

        // Look up the upstream (remote tracking) branch for the current branch.
        var upstreamRefPtr: OpaquePointer?
        guard git_branch_upstream(&upstreamRefPtr, headRef) == 0,
              let upstreamRef = upstreamRefPtr else { return (0, 0) }
        defer { git_reference_free(upstreamRef) }

        guard let upstreamOIDPtr = git_reference_target(upstreamRef) else { return (0, 0) }
        let upstreamOID = upstreamOIDPtr.pointee

        // Compute graph distance between the two tips.
        var ahead  = 0
        var behind = 0
        var localCopy    = localOID
        var upstreamCopy = upstreamOID
        guard git_graph_ahead_behind(&ahead, &behind, pointer,
                                     &localCopy, &upstreamCopy) == 0 else { return (0, 0) }
        return (ahead, behind)
    }
}
