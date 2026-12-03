import Testing
import Foundation
@testable import ComfySwiftSDK

@Suite("Cloud project header", .serialized)
struct ProjectHeaderTests {

    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [URLRequest] = []
        func record(_ request: URLRequest) {
            lock.lock(); requests.append(request); lock.unlock()
        }
        var all: [URLRequest] {
            lock.lock(); defer { lock.unlock() }; return requests
        }
    }

    private static func response(_ request: URLRequest, _ status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    /// Answers uploads and submits with success and records every request.
    private func installSuccess(_ box: RequestBox) {
        TestURLProtocol.install { request in
            box.record(request)
            if request.url?.path.hasSuffix("api/upload/image") == true {
                return (Self.response(request), #"{"name": "uploaded.png"}"#.data(using: .utf8)!)
            }
            return (Self.response(request), #"{"prompt_id": "job-1"}"#.data(using: .utf8)!)
        }
    }

    private func makeTransport(
        projectId: String?,
        credential: ComfyCredential = .apiKey("test-key")
    ) -> Transport {
        Transport(
            session: TestURLProtocol.makeStubSession(),
            baseURL: URL(string: "https://example.test")!,
            credential: credential,
            projectId: projectId
        )
    }

    /// A refreshable OAuth credential whose refreshes are recorded in `refreshes`.
    private func refreshableCredential(_ refreshes: RequestBox) -> ComfyCredential {
        .oauthRefreshable(
            tokenProvider: { "token" },
            refreshProvider: {
                refreshes.record(URLRequest(url: URL(string: "https://refresh.test")!))
                return "refresh"
            },
            tokenStore: { _ in },
            expiryProvider: { Date().addingTimeInterval(3600) }
        )
    }

    private func runWithImage(projectId: String? = nil) -> WorkflowRequest {
        WorkflowRequest(
            workflowJSON: ["1": ["class_type": "LoadImage", "inputs": ["image": ""]]],
            inputs: [.image(Data([0x01]), mimeType: "image/png")],
            projectId: projectId
        )
    }

    private static func headers(_ requests: [URLRequest]) -> [String?] {
        requests.map { $0.value(forHTTPHeaderField: "X-Comfy-Project-ID") }
    }

    @Test("client default project is sent on the run's upload and submit")
    func defaultOnly() async throws {
        let box = RequestBox()
        installSuccess(box)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeTransport(projectId: "p-default").submitJob(runWithImage())

        #expect(box.all.map { $0.url?.path } == ["/api/upload/image", "/api/prompt"])
        #expect(Self.headers(box.all) == ["p-default", "p-default"])
    }

    @Test("per-run project wins over the client default")
    func overrideWins() async throws {
        let box = RequestBox()
        installSuccess(box)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeTransport(projectId: "p-default")
            .submitJob(runWithImage(projectId: "p-run"))

        #expect(Self.headers(box.all) == ["p-run", "p-run"])
    }

    @Test("per-run project applies without a client default; an empty override falls back")
    func overrideWithoutDefaultAndEmptyOverride() async throws {
        let box = RequestBox()
        installSuccess(box)
        defer { TestURLProtocol.uninstall() }

        _ = try await makeTransport(projectId: nil).submitJob(runWithImage(projectId: "p-run"))
        _ = try await makeTransport(projectId: "p-default").submitJob(runWithImage(projectId: ""))

        #expect(Self.headers(box.all) == ["p-run", "p-run", "p-default", "p-default"])
    }

    @Test("no project anywhere sends no header, and the request is otherwise unchanged")
    func noProjectNoHeader() async throws {
        let withNone = RequestBox()
        installSuccess(withNone)
        _ = try await makeTransport(projectId: nil).submitJob(runWithImage())
        _ = try await makeTransport(projectId: "").submitJob(runWithImage())
        TestURLProtocol.uninstall()

        #expect(withNone.all.count == 4)
        for request in withNone.all {
            #expect(request.value(forHTTPHeaderField: "X-Comfy-Project-ID") == nil)
        }

        // Same header set as a project-scoped request, less the project header.
        let withProject = RequestBox()
        installSuccess(withProject)
        _ = try await makeTransport(projectId: "p-default").submitJob(runWithImage())
        TestURLProtocol.uninstall()

        for (plain, scoped) in zip(withNone.all.prefix(2), withProject.all) {
            var expected = scoped.allHTTPHeaderFields ?? [:]
            expected.removeValue(forKey: "X-Comfy-Project-ID")
            var actual = plain.allHTTPHeaderFields ?? [:]
            // The multipart boundary is random per upload.
            if actual["Content-Type"]?.hasPrefix("multipart/") == true {
                actual.removeValue(forKey: "Content-Type")
                expected.removeValue(forKey: "Content-Type")
            }
            #expect(actual == expected)
        }
    }

    @Test("status, cancel and output requests carry no project header")
    func jobScopedReadsCarryNoHeader() async throws {
        let box = RequestBox()
        TestURLProtocol.install { request in
            box.record(request)
            if request.url?.path.hasPrefix("/api/jobs/") == true,
               request.httpMethod == "GET" {
                return (Self.response(request), #"{"id": "job-1", "status": "pending"}"#.data(using: .utf8)!)
            }
            return (Self.response(request), Data([0x89]))
        }
        defer { TestURLProtocol.uninstall() }

        let transport = makeTransport(projectId: "p-default")
        _ = try? await transport.fetchJobStatus(id: "job-1")
        _ = try? await transport.downloadView(filename: "a.png", subfolder: "", type: "output")
        await transport.cancelJob(id: "job-1")

        #expect(box.all.count == 3)
        #expect(Self.headers(box.all) == [nil, nil, nil])
    }

    @Test("the Router surface never receives the project header")
    func noHeaderToRouter() async throws {
        let box = RequestBox()
        TestURLProtocol.install { request in
            box.record(request)
            return (Self.response(request), #"{"images":[]}"#.data(using: .utf8)!)
        }
        defer { TestURLProtocol.uninstall() }

        let session = TestURLProtocol.makeStubSession()
        let transport = Transport(
            session: session,
            baseURL: URL(string: "https://cloud.comfy.org")!,
            credential: .apiKey("test-key"),
            projectId: "p-default"
        )
        let models = RouterModels(
            baseURL: RouterModels.defaultBaseURL,
            transport: RouterTransport(
                session: session,
                baseURL: RouterModels.defaultBaseURL,
                transport: transport
            )
        )
        let result = try await models.run("bfl/flux-2-pro", input: ["prompt": "a cat"])

        #expect(result.output["images"].arrayValue?.isEmpty == true)
        #expect(box.all.count == 1)
        #expect(box.all.first?.url?.host == "api.comfy.org")
        #expect(Self.headers(box.all) == [nil])
    }

    @Test(
        "a refused project maps to a stable serverRejected identifier",
        arguments: [
            (404, "not_found", "project_not_found"),
            (403, "permission_denied", "project_access_denied"),
            (403, "projects_not_available", "projects_not_available"),
            (403, "project_frozen", "project_frozen"),
            (400, "project_id_invalid", "project_id_invalid"),
        ]
    )
    func refusalMapping(status: Int, code: String, expected: String) async {
        let box = RequestBox()
        TestURLProtocol.install { request in
            box.record(request)
            let body = #"{"code": "\#(code)", "message": "refused"}"#
            return (Self.response(request, status), body.data(using: .utf8)!)
        }
        defer { TestURLProtocol.uninstall() }

        // A refreshable OAuth credential: a 403 read as `.authInvalid` would refresh and re-send.
        let refreshes = RequestBox()
        let credential = refreshableCredential(refreshes)
        let request = WorkflowRequest(workflowJSON: ["1": [:]], projectId: "p-x")
        do {
            _ = try await makeTransport(projectId: nil, credential: credential).submitJob(request)
            Issue.record("expected a project refusal")
        } catch let ComfyError.serverRejected(reason: .other(identifier)) {
            #expect(identifier == expected)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(box.all.count == 1)
        #expect(refreshes.all.isEmpty)
    }

    @Test("without a project header a 403 keeps its existing auth mapping")
    func noProjectKeeps403AsAuth() async {
        TestURLProtocol.install { request in
            let body = #"{"code": "permission_denied", "message": "refused"}"#
            return (Self.response(request, 403), body.data(using: .utf8)!)
        }
        defer { TestURLProtocol.uninstall() }

        do {
            _ = try await makeTransport(projectId: nil)
                .submitJob(WorkflowRequest(workflowJSON: ["1": [:]]))
            Issue.record("expected authInvalid")
        } catch ComfyError.authInvalid {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test(
        "a project id that cannot be a header value is refused before any request",
        arguments: [
            "p-1\r\nX: 1", "p-1\n", "p-1\u{2028}x", "p-1\u{2029}x", "p-1\u{85}x",
            "p-1\u{7F}", "p 1", "p-é", "p-1\0", String(repeating: "a", count: 129),
        ]
    )
    func unsafeProjectIdRefusedLocally(projectId: String) async {
        let box = RequestBox()
        installSuccess(box)
        defer { TestURLProtocol.uninstall() }

        do {
            _ = try await makeTransport(projectId: projectId).submitJob(runWithImage())
            Issue.record("expected project_id_invalid")
        } catch let ComfyError.serverRejected(reason: .other(identifier)) {
            #expect(identifier == "project_id_invalid")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(box.all.isEmpty)
    }

    @Test("a 128-byte project id is accepted")
    func maxLengthProjectIdAccepted() async throws {
        let box = RequestBox()
        installSuccess(box)
        defer { TestURLProtocol.uninstall() }

        let id = String(repeating: "a", count: 128)
        _ = try await makeTransport(projectId: id).submitJob(runWithImage())
        #expect(Self.headers(box.all) == [id, id])
    }

    @Test(
        "with a project header, an unrecognised 401/403 still refreshes once and re-sends",
        arguments: [
            (403, #"{"code": "some_other_code", "message": "no"}"#),
            (403, "<html>Forbidden</html>"),
            (401, #"{"code": "not_found", "message": "no"}"#),
        ]
    )
    func unrecognisedAuthFailureKeepsRefreshRetry(status: Int, body: String) async {
        let box = RequestBox()
        TestURLProtocol.install { request in
            if request.url?.path == "/oauth/token" {
                let tokens = #"{"access_token":"new","refresh_token":"new-refresh","expires_in":900}"#
                return (Self.response(request), tokens.data(using: .utf8)!)
            }
            box.record(request)
            return (Self.response(request, status), body.data(using: .utf8)!)
        }
        defer { TestURLProtocol.uninstall() }

        let refreshes = RequestBox()
        let request = WorkflowRequest(workflowJSON: ["1": [:]], projectId: "p-x")
        do {
            _ = try await makeTransport(projectId: nil, credential: refreshableCredential(refreshes))
                .submitJob(request)
            Issue.record("expected authExpired")
        } catch ComfyError.authExpired {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(refreshes.all.count == 1)
        #expect(box.all.count == 2)
        #expect(Self.headers(box.all) == ["p-x", "p-x"])
    }

    @Test("a refused project on the upload request maps before the submit is sent")
    func refusalOnUpload() async {
        let box = RequestBox()
        TestURLProtocol.install { request in
            box.record(request)
            let body = #"{"code": "not_found", "message": "Not found"}"#
            return (Self.response(request, 404), body.data(using: .utf8)!)
        }
        defer { TestURLProtocol.uninstall() }

        do {
            _ = try await makeTransport(projectId: "p-x").submitJob(runWithImage())
            Issue.record("expected project_not_found")
        } catch let ComfyError.serverRejected(reason: .other(identifier)) {
            #expect(identifier == "project_not_found")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(box.all.map { $0.url?.path } == ["/api/upload/image"])
    }

    @Test("a real ComfyCloudClient sends its default project on submit")
    func publicClientSendsHeader() async throws {
        let box = RequestBox()
        installSuccess(box)
        defer { TestURLProtocol.uninstall() }

        let client = ComfyCloudClient(
            credential: .apiKey("test-key"),
            projectId: "p-default",
            session: TestURLProtocol.makeStubSession()
        )
        let handle = try await client.submit(WorkflowRequest(workflowJSON: ["1": [:]]))

        #expect(handle.id == "job-1")
        #expect(box.all.map { $0.url?.absoluteString } == ["https://cloud.comfy.org/api/prompt"])
        #expect(Self.headers(box.all) == ["p-default"])
    }
}
