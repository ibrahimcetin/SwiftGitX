//
//  RemoteCallbacks.swift
//  SwiftGitX
//
//  Credentials, progress reporting and push-rejection detection for network
//  operations (clone, fetch, pull, push).
//

import libgit2

/// A credential handed to libgit2 when a remote asks for authentication.
public enum Credential: Sendable {
    /// HTTP(S) basic authentication. For token-based hosts (Gitea, GitHub, GitLab)
    /// pass the personal access token as `password`.
    case userPassword(username: String, password: String)
}

/// Describes a credential request from a remote.
public struct CredentialRequest: Sendable {
    /// The URL being accessed.
    public let url: String
    /// The username embedded in the URL, if any.
    public let usernameFromURL: String?
    /// 1 for the first request during this operation; higher values mean the
    /// previous credential was rejected or the transport reconnected.
    public let attempt: Int
}

/// Returns a credential for the request, or `nil` to give up (authentication fails).
public typealias CredentialProvider = @Sendable (CredentialRequest) -> Credential?

/// Progress of the upload phase of a push.
public struct PushProgress: Sendable {
    public let current: Int
    public let total: Int
    public let bytes: Int
}

/// Callbacks used by network operations.
///
/// All closures are called on the thread running the libgit2 operation, never on
/// the main thread. Hop to the main actor yourself to update the UI, and keep the
/// handlers cheap: progress handlers can fire thousands of times per second.
public struct RemoteCallbacks: Sendable {
    public static let none = RemoteCallbacks()

    /// The maximum number of credential requests answered per operation before
    /// giving up. Prevents endless retries when the server rejects a credential.
    public static let maxCredentialAttempts = 3

    public var credentials: CredentialProvider?
    public var transferProgress: (@Sendable (TransferProgress) -> Void)?
    public var pushProgress: (@Sendable (PushProgress) -> Void)?
    /// Messages sent by the server ("Counting objects: 42% …", hook output).
    public var serverMessage: (@Sendable (String) -> Void)?

    public init(
        credentials: CredentialProvider? = nil,
        transferProgress: (@Sendable (TransferProgress) -> Void)? = nil,
        pushProgress: (@Sendable (PushProgress) -> Void)? = nil,
        serverMessage: (@Sendable (String) -> Void)? = nil
    ) {
        self.credentials = credentials
        self.transferProgress = transferProgress
        self.pushProgress = pushProgress
        self.serverMessage = serverMessage
    }
}

// MARK: - libgit2 bridge

/// State shared with the C callbacks through libgit2's `payload` pointer.
final class RemoteCallbacksPayload {
    let callbacks: RemoteCallbacks
    let transferProgress: TransferProgressHandler?
    var credentialAttempts = 0
    /// Reference updates the server refused during a push: (refname, reason).
    var rejectedReferences: [(reference: String, reason: String)] = []

    init(_ callbacks: RemoteCallbacks, transferProgress: TransferProgressHandler? = nil) {
        self.callbacks = callbacks
        self.transferProgress = transferProgress ?? callbacks.transferProgress
    }

    /// Fills `gitCallbacks` and returns the retained payload. The caller must
    /// `release()` it after the libgit2 call returns.
    func install(into gitCallbacks: inout git_remote_callbacks) -> Unmanaged<RemoteCallbacksPayload> {
        gitCallbacks.credentials = credentialsCallback
        gitCallbacks.transfer_progress = transferProgressCallback
        gitCallbacks.push_transfer_progress = pushProgressCallback
        gitCallbacks.sideband_progress = sidebandCallback
        gitCallbacks.push_update_reference = pushUpdateReferenceCallback
        let unmanaged = Unmanaged.passRetained(self)
        gitCallbacks.payload = unmanaged.toOpaque()
        return unmanaged
    }

    /// Throws if the server refused any reference update during a push.
    /// libgit2 reports those through a callback, not through the return code.
    func throwIfPushRejected() throws(SwiftGitXError) {
        guard let first = rejectedReferences.first else { return }
        let reason = first.reason.lowercased()
        let isNonFastForward = reason.contains("non-fast-forward") || reason.contains("fetch first")
        throw SwiftGitXError(
            code: isNonFastForward ? .nonFastForward : .error,
            operation: .push,
            category: .reference,
            message: isNonFastForward
                ? "The remote has commits you don't have (\(first.reference)). Pull, then push again."
                : "The remote rejected \(first.reference): \(first.reason)"
        )
    }
}

private func payloadObject(_ payload: UnsafeMutableRawPointer?) -> RemoteCallbacksPayload? {
    guard let payload else { return nil }
    return Unmanaged<RemoteCallbacksPayload>.fromOpaque(payload).takeUnretainedValue()
}

private let credentialsCallback: git_credential_acquire_cb = { out, url, usernameFromURL, allowedTypes, payload in
    guard let out, let box = payloadObject(payload), let provider = box.callbacks.credentials else {
        return GIT_PASSTHROUGH.rawValue
    }
    guard allowedTypes & GIT_CREDENTIAL_USERPASS_PLAINTEXT.rawValue != 0 else {
        // SSH keys etc. are not supported by the provider.
        return GIT_PASSTHROUGH.rawValue
    }

    box.credentialAttempts += 1
    guard box.credentialAttempts <= RemoteCallbacks.maxCredentialAttempts else {
        _ = git_error_set_str(
            Int32(GIT_ERROR_NET.rawValue),
            "Authentication failed: the server rejected the credentials. Check the access token and its scopes."
        )
        return GIT_EAUTH.rawValue
    }

    let request = CredentialRequest(
        url: url.map { String(cString: $0) } ?? "",
        usernameFromURL: usernameFromURL.map { String(cString: $0) },
        attempt: box.credentialAttempts
    )
    guard let credential = provider(request) else {
        _ = git_error_set_str(
            Int32(GIT_ERROR_NET.rawValue),
            "Authentication required: no credentials are configured for this remote."
        )
        return GIT_EAUTH.rawValue
    }

    switch credential {
    case let .userPassword(username, password):
        return git_credential_userpass_plaintext_new(out, username, password)
    }
}

private let transferProgressCallback: git_indexer_progress_cb = { stats, payload in
    guard !Task.isCancelled else { return 1 }  // Non-zero cancels the transfer.
    guard let stats = stats?.pointee, let handler = payloadObject(payload)?.transferProgress else { return 0 }
    handler(TransferProgress(from: stats))
    return 0
}

private let pushProgressCallback: git_push_transfer_progress_cb = { current, total, bytes, payload in
    guard !Task.isCancelled else { return 1 }
    guard let handler = payloadObject(payload)?.callbacks.pushProgress else { return 0 }
    handler(PushProgress(current: Int(current), total: Int(total), bytes: Int(bytes)))
    return 0
}

private let sidebandCallback: git_transport_message_cb = { string, length, payload in
    guard !Task.isCancelled else { return 1 }
    guard let string, length > 0, let handler = payloadObject(payload)?.callbacks.serverMessage else { return 0 }
    let buffer = UnsafeRawBufferPointer(start: string, count: Int(length))
    handler(String(decoding: buffer, as: UTF8.self))
    return 0
}

private let pushUpdateReferenceCallback: git_push_update_reference_cb = { refname, status, payload in
    // A non-NULL status means the server rejected this reference update.
    guard let status, let box = payloadObject(payload) else { return 0 }
    box.rejectedReferences.append((
        reference: refname.map { String(cString: $0) } ?? "(unknown)",
        reason: String(cString: status)
    ))
    return 0
}
