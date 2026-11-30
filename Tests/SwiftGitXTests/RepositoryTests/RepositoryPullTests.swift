import Foundation
import SwiftGitX
import Testing

@Suite("Repository - Pull and remote callbacks", .tags(.repository, .operation))
final class RepositoryPullTests: SwiftGitXTest {
    /// A bare remote with one commit on its default branch, plus a clone of it.
    private func makeRemoteAndClone(name: String = #function) async throws -> (remote: Repository, clone: Repository) {
        let seed = mockRepository(name: name, suffix: "--seed")
        try seed.mockCommit(message: "Initial", file: seed.mockFile(name: "README.md"))

        let remote = mockRepository(name: name, suffix: "--remote", isBare: true)
        try seed.remote.add(named: "origin", at: remote.path)
        try await seed.push()

        let clone = try await Repository.clone(from: remote.path, to: mockDirectory(name: name, suffix: "--clone"))
        return (remote, clone)
    }

    @Test("Pull fast-forwards to the upstream and reports progress")
    func pullFastForwards() async throws {
        let (remote, clone) = try await makeRemoteAndClone()

        let other = try await Repository.clone(from: remote.path, to: mockDirectory(suffix: "--other"))
        for index in 0..<5 {
            try other.mockCommit(message: "Commit \(index)", file: other.mockFile(name: "File\(index).md"))
        }
        try await other.push()

        let progressCalls = Counter()
        try await clone.pull(callbacks: RemoteCallbacks(transferProgress: { _ in progressCalls.increment() }))

        #expect(try clone.HEAD.target.id == other.HEAD.target.id)
        #expect(clone.aheadBehind() == (0, 0))
        #expect(progressCalls.value > 0)
    }

    @Test("Pull merges the current branch even when another branch sorts first")
    func pullUsesCurrentBranch() async throws {
        let (remote, clone) = try await makeRemoteAndClone()

        let other = try await Repository.clone(from: remote.path, to: mockDirectory(suffix: "--other"))
        let mainBranch = try other.branch.current.name

        // A branch whose name sorts before the default branch, with its own commit.
        let headCommit = try #require(try other.HEAD.target as? Commit)
        let feature = try other.branch.create(named: "aaa-feature", target: headCommit)
        try other.switch(to: feature)
        try other.mockCommit(message: "Feature", file: other.mockFile(name: "Feature.md"))
        try await other.push()

        try other.switch(to: other.branch.get(named: mainBranch))
        try other.mockCommit(message: "Main", file: other.mockFile(name: "Main.md"))
        try await other.push()
        let mainTip = try other.HEAD.target.id

        try await clone.pull()

        #expect(try clone.HEAD.target.id == mainTip)
    }

    @Test("Pull into a new repository with an unborn branch")
    func pullIntoUnbornBranch() async throws {
        let (remote, clone) = try await makeRemoteAndClone()
        let fresh = mockRepository(suffix: "--fresh")
        try fresh.remote.add(named: "origin", at: remote.path)
        // The unborn branch has the same default name as the seed's branch.

        try await fresh.pull()

        #expect(try fresh.HEAD.target.id == clone.HEAD.target.id)
        #expect(FileManager.default.fileExists(atPath: try fresh.workingDirectory.appending(path: "README.md").path))
    }

    @Test("Push throws when the remote has commits the local branch lacks")
    func pushRejectedWhenBehind() async throws {
        let (remote, clone) = try await makeRemoteAndClone()

        let other = try await Repository.clone(from: remote.path, to: mockDirectory(suffix: "--other"))
        try other.mockCommit(message: "Theirs", file: other.mockFile(name: "Theirs.md"))
        try await other.push()

        try clone.mockCommit(message: "Ours", file: clone.mockFile(name: "Ours.md"))

        let error = await #expect(throws: SwiftGitXError.self) {
            try await clone.push()
        }
        #expect(error?.code == .nonFastForward)
        #expect(try remote.HEAD.target.id == other.HEAD.target.id)
    }

    @Test("setURL keeps the upstream configuration")
    func setURLKeepsUpstream() async throws {
        let (remote, clone) = try await makeRemoteAndClone()
        #expect(try clone.branch.current.upstream != nil)

        let origin = try clone.remote.get(named: "origin")
        try clone.remote.setURL(remote.path, for: origin)

        #expect(try clone.branch.current.upstream != nil)
        #expect(try clone.remote.get(named: "origin").url == remote.path)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
