import Foundation
import XCTest

@testable import MusicBox

final class MCPServerTests: XCTestCase {
    // MARK: - HTTP parsing

    func testHTTPParserReadsContentLengthBodiesAndLeavesPipelinedBytes() throws {
        let first = "POST /mcp?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 2\r\nX-Token: a\r\nx-token: b\r\n\r\n{}"
        let second = "GET /mcp HTTP/1.1\r\n\r\n"
        let buffer = Data((first + second).utf8)

        guard case .request(let request, let consumed) = HTTPRequestParser.parse(buffer) else {
            return XCTFail("Expected a complete request")
        }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/mcp")
        XCTAssertEqual(request.header("X-TOKEN"), "a, b")
        XCTAssertEqual(request.body, Data("{}".utf8))
        XCTAssertEqual(consumed, first.utf8.count)

        guard case .request(let next, _) = HTTPRequestParser.parse(buffer.dropFirst(consumed)) else {
            return XCTFail("Expected the pipelined request")
        }
        XCTAssertEqual(next.method, "GET")
    }

    func testHTTPParserWaitsForBodiesAndRejectsOversizedOrMalformedRequests() {
        XCTAssertEqual(
            HTTPRequestParser.parse(Data("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}".utf8)),
            .incomplete
        )
        XCTAssertEqual(
            HTTPRequestParser.parse(Data("POST /mcp HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n".utf8)),
            .failure(status: 413)
        )
        XCTAssertEqual(HTTPRequestParser.parse(Data("POST /mcp\r\n\r\n".utf8)), .failure(status: 400))
        XCTAssertEqual(HTTPRequestParser.parse(Data("GET / HTTP/2\r\n\r\n".utf8)), .failure(status: 505))
    }

    func testHTTPParserDecodesChunkedBodies() {
        let raw = "POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3;ext=1\r\n:1}\r\n0\r\n\r\n"
        guard case .request(let request, let consumed) = HTTPRequestParser.parse(Data(raw.utf8)) else {
            return XCTFail("Expected a complete chunked request")
        }
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), #"{"a":1}"#)
        XCTAssertEqual(consumed, raw.utf8.count)
        XCTAssertEqual(
            HTTPRequestParser.parse(Data("POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"".utf8)),
            .incomplete
        )
    }

    // MARK: - Endpoint

    @MainActor
    func testEndpointNegotiatesProtocolListsToolsAndAcceptsNotifications() async throws {
        let endpoint = MCPEndpoint(tools: StubToolProvider(), serverVersion: "9.9")

        let initialize = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#))
        XCTAssertEqual(initialize.status, 200)
        XCTAssertEqual(initialize.header("Content-Type"), "application/json")
        let result = try MCPJSON.decode(initialize.body)["result"]
        XCTAssertEqual(result?["protocolVersion"], "2025-06-18")
        XCTAssertEqual(result?["serverInfo"]?["version"], "9.9")
        XCTAssertEqual(result?["capabilities"]?["tools"], ["listChanged": false])

        let unknownVersion = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#))
        XCTAssertEqual(try MCPJSON.decode(unknownVersion.body)["result"]?["protocolVersion"], .string(MCPEndpoint.supportedProtocolVersions[0]))

        let notification = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        XCTAssertEqual(notification.status, 202)
        XCTAssertTrue(notification.body.isEmpty)

        let list = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","id":"list","method":"tools/list"}"#))
        let tools = try MCPJSON.decode(list.body)["result"]?["tools"]?.arrayValue
        XCTAssertEqual(tools?.compactMap { $0["name"]?.stringValue }, ["echo"])

        let call = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"value":"hi"}}}"#))
        let callResult = try MCPJSON.decode(call.body)["result"]
        XCTAssertEqual(callResult?["isError"], false)
        XCTAssertEqual(callResult?["structuredContent"], ["value": "hi"])
        XCTAssertEqual(callResult?["content"]?.arrayValue?.first?["text"], #"{"value":"hi"}"#)

        let unknownTool = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"missing"}}"#))
        XCTAssertEqual(try MCPJSON.decode(unknownTool.body)["error"]?["code"], -32602)

        let unknownMethod = await endpoint.respond(to: post(#"{"jsonrpc":"2.0","id":5,"method":"resources/list"}"#))
        XCTAssertEqual(try MCPJSON.decode(unknownMethod.body)["error"]?["code"], -32601)

        let parseError = await endpoint.respond(to: post("{"))
        XCTAssertEqual(parseError.status, 400)
        XCTAssertEqual(try MCPJSON.decode(parseError.body)["error"]?["code"], -32700)
    }

    @MainActor
    func testEndpointEnforcesOriginAuthenticationMethodAndProtocolHeader() async {
        let endpoint = MCPEndpoint(tools: StubToolProvider(), serverVersion: "1")
        endpoint.authorization = { MCPEndpoint.Authorization(headerName: "X-MusicBox-Key", value: "secret") }
        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#

        let missing = await endpoint.respond(to: post(ping))
        XCTAssertEqual(missing.status, 401)
        let wrong = await endpoint.respond(to: post(ping, headers: ["x-musicbox-key": "secreT"]))
        XCTAssertEqual(wrong.status, 401)
        let authorized = await endpoint.respond(to: post(ping, headers: ["x-musicbox-key": "secret"]))
        XCTAssertEqual(authorized.status, 200)

        let foreignOrigin = await endpoint.respond(
            to: post(ping, headers: ["x-musicbox-key": "secret", "origin": "https://evil.example"])
        )
        XCTAssertEqual(foreignOrigin.status, 403)
        let localOrigin = await endpoint.respond(
            to: post(ping, headers: ["x-musicbox-key": "secret", "origin": "http://localhost:6274"])
        )
        XCTAssertEqual(localOrigin.status, 200)

        let get = await endpoint.respond(to: HTTPRequest(
            method: "GET", target: "/mcp", version: "HTTP/1.1", headers: ["x-musicbox-key": "secret"], body: Data()
        ))
        XCTAssertEqual(get.status, 405)
        XCTAssertEqual(get.header("Allow"), "POST")

        let wrongPath = await endpoint.respond(to: post(ping, target: "/other", headers: ["x-musicbox-key": "secret"]))
        XCTAssertEqual(wrongPath.status, 404)

        let badVersion = await endpoint.respond(
            to: post(ping, headers: ["x-musicbox-key": "secret", "mcp-protocol-version": "2000-01-01"])
        )
        XCTAssertEqual(badVersion.status, 400)
    }

    // MARK: - Tools

    @MainActor
    func testToolsCallRepositoryWithParsedArguments() async throws {
        let harness = try makeToolHarness()
        let tools = harness.tools

        let search = try await call(tools, "search_songs", ["query": "  hello  ", "limit": 5])
        XCTAssertEqual(harness.repository.searches.first?.query, "hello")
        XCTAssertEqual(harness.repository.searches.first?.limit, 5)
        let song = search["songs"]?.arrayValue?.first
        XCTAssertEqual(song?["id"], 11)
        XCTAssertEqual(song?["artists"], ["Artist"])
        XCTAssertEqual(song?["duration_seconds"], 215)

        let playlists = try await call(tools, "list_playlists", [:])
        XCTAssertEqual(playlists["playlists"]?.arrayValue?.map { $0["owned"] }, [true, false])
        XCTAssertEqual(playlists["playlists"]?.arrayValue?.first?["private"], true)
        XCTAssertEqual(playlists["has_more"], true)
        let nextPage = try await call(tools, "list_playlists", ["limit": 2, "offset": 2])
        XCTAssertEqual(nextPage["offset"], 2)
        XCTAssertEqual(harness.repository.playlistRequests.map(\.limit), [100, 2])
        XCTAssertEqual(harness.repository.playlistRequests.map(\.offset), [0, 2])

        let created = try await call(tools, "create_playlist", ["name": "Road Trip", "private": true])
        XCTAssertEqual(harness.repository.createdPlaylists.first?.name, "Road Trip")
        XCTAssertEqual(harness.repository.createdPlaylists.first?.isPrivate, true)
        XCTAssertEqual(created["playlist"]?["id"], 900)

        _ = try await call(tools, "add_songs_to_playlist", ["playlist_id": "900", "song_ids": [11, "12", 11]])
        XCTAssertEqual(harness.repository.trackUpdates.first?.playlistID, 900)
        XCTAssertEqual(harness.repository.trackUpdates.first?.trackIDs, [11, 12])
        XCTAssertEqual(harness.repository.trackUpdates.first?.operation, .add)

        _ = try await call(tools, "match_cloud_song", ["cloud_song_id": 500, "song_id": 11])
        _ = try await call(tools, "unmatch_cloud_song", ["cloud_song_id": 500])
        XCTAssertEqual(harness.repository.matches.map(\.userID), [42, 42])
        XCTAssertEqual(harness.repository.matches.map(\.songID), [500, 500])
        XCTAssertEqual(harness.repository.matches.map(\.adjustedSongID), [11, 0])
    }

    @MainActor
    func testToolsReportInvalidArgumentsAndSignedOutStateAsToolErrors() async throws {
        let harness = try makeToolHarness()

        let missingQuery = await harness.tools.callTool(named: "search_songs", arguments: [:])
        XCTAssertEqual(missingQuery?.isError, true)
        XCTAssertEqual(missingQuery?.text, "query is required.")

        let badIDs = await harness.tools.callTool(
            named: "add_songs_to_playlist",
            arguments: ["playlist_id": 1, "song_ids": [0]]
        )
        XCTAssertEqual(badIDs?.isError, true)
        XCTAssertTrue(harness.repository.trackUpdates.isEmpty)

        let relativePath = await harness.tools.callTool(
            named: "upload_to_cloud",
            arguments: ["files": [["file_path": "song.mp3"]]]
        )
        XCTAssertEqual(relativePath?.isError, true)
        XCTAssertEqual(relativePath?.text, "No files were queued.\nfiles[0] song.mp3: file_path must be an absolute path.")
        let badStatusIDs = await harness.tools.callTool(named: "get_transfer_status", arguments: ["job_ids": [1]])
        XCTAssertEqual(badStatusIDs?.text, "job_ids must contain only strings.")

        harness.account.profile = nil
        let signedOut = await harness.tools.callTool(named: "list_playlists", arguments: [:])
        XCTAssertEqual(signedOut?.isError, true)
        let unknown = await harness.tools.callTool(named: "nope", arguments: [:])
        XCTAssertNil(unknown)
    }

    @MainActor
    func testListPlaylistSongsReportsCloudStateAndFiltersSongsWithoutCloudFiles() async throws {
        let harness = try makeToolHarness()
        harness.repository.detail = (
            tracks: [makeSong(id: 1), makeSong(id: 2, cloudFileName: "two.flac")],
            trackIDs: [1, 2, 3, 4, 5, 6]
        )
        harness.repository.songsByID = [
            3: makeSong(id: 3, cloudFileName: "three.mp3"),
            4: makeSong(id: 4),
            6: makeSong(id: 6),
        ]

        let page = try await call(
            harness.tools, "list_playlist_songs", ["playlist_id": 77, "limit": 3, "offset": 1]
        )
        XCTAssertEqual(harness.repository.detailRequests, [77])
        XCTAssertEqual(harness.repository.songRequests, [[3, 4]], "Only the requested page is loaded")
        XCTAssertEqual(harness.repository.cachedReads, [false, false], "Cloud state must not come from the cache")
        let songs = try XCTUnwrap(page["songs"]?.arrayValue)
        XCTAssertEqual(songs.map { $0["id"] }, [2, 3, 4])
        XCTAssertEqual(songs.map { $0["in_cloud"] }, [true, true, false])
        XCTAssertEqual(songs.map { $0["cloud_file_name"] }, ["two.flac", "three.mp3", .null])
        XCTAssertEqual(songs.last, [
            "id": 4,
            "name": "Song 4",
            "artists": ["Artist 4"],
            "album": "Album 4",
            "album_id": 40,
            "duration_seconds": 185,
            "in_cloud": false,
            "cloud_file_name": .null,
        ])
        XCTAssertEqual(page["total_songs"], 6)
        XCTAssertEqual(page["total_results"], 6)
        XCTAssertEqual(page["has_more"], true)

        let missing = try await call(
            harness.tools, "list_playlist_songs", ["playlist_id": 77, "in_cloud": false, "limit": 2]
        )
        XCTAssertEqual(harness.repository.songRequests.last, [3, 4, 5, 6], "A filter scans every song")
        XCTAssertEqual(missing["songs"]?.arrayValue?.map { $0["id"] }, [1, 4])
        XCTAssertEqual(missing["total_results"], 3, "Song 5 has no details and is skipped")
        XCTAssertEqual(missing["has_more"], true)
        let lastMissing = try await call(
            harness.tools, "list_playlist_songs", ["playlist_id": 77, "in_cloud": false, "limit": 2, "offset": 2]
        )
        XCTAssertEqual(lastMissing["songs"]?.arrayValue?.map { $0["id"] }, [6])
        XCTAssertEqual(lastMissing["has_more"], false)

        let badFilter = await harness.tools.callTool(
            named: "list_playlist_songs", arguments: ["playlist_id": 77, "in_cloud": "no"]
        )
        XCTAssertEqual(badFilter?.text, "in_cloud must be a boolean.")
        harness.repository.detail = nil
        let failed = await harness.tools.callTool(named: "list_playlist_songs", arguments: ["playlist_id": 9])
        XCTAssertEqual(failed?.isError, true)
        XCTAssertEqual(failed?.text, "Unable to load playlist 9.")
    }

    @MainActor
    func testListCloudFilesFiltersAcrossPagesAndPaginatesMatches() async throws {
        let harness = try makeToolHarness()
        harness.repository.allCloudFiles = (0..<250).map {
            makeCloudFile(songID: UInt64($0 + 1), fileName: "file-\($0).mp3")
        } + [
            makeCloudFile(songID: 1_001, fileName: "track.flac", songName: "Needle One"),
            makeCloudFile(songID: 1_002, fileName: "needle-two.mp3"),
            makeCloudFile(songID: 1_003, fileName: "needle-three.mp3"),
        ]

        let firstPage = try await call(harness.tools, "list_cloud_files", ["query": "NEEDLE", "limit": 2])
        XCTAssertEqual(firstPage["files"]?.arrayValue?.map { $0["cloud_song_id"] }, [1_001, 1_002])
        XCTAssertEqual(firstPage["files"]?.arrayValue?.map { $0["matched_song_id"] }, [11_001, .null])
        XCTAssertEqual(firstPage["has_more"], true)
        XCTAssertEqual(harness.repository.cloudOffsets, [0, 200])

        let secondPage = try await call(
            harness.tools, "list_cloud_files", ["query": "needle", "limit": 2, "offset": 2]
        )
        XCTAssertEqual(secondPage["files"]?.arrayValue?.map { $0["cloud_song_id"] }, [1_003])
        XCTAssertEqual(secondPage["has_more"], false)
    }

    @MainActor
    func testListCloudFilesRetriesTransientFailuresAndReportsTheCause() async throws {
        let harness = try makeToolHarness()
        let decomposedName = "シャイニーカラーズ - ざ.flac".decomposedStringWithCanonicalMapping
        harness.repository.allCloudFiles = [makeCloudFile(songID: 5, fileName: decomposedName)]
        harness.repository.cloudFailures = 2

        let recovered = try await call(harness.tools, "list_cloud_files", ["query": "ざ"])
        let fileName = try XCTUnwrap(recovered["files"]?.arrayValue?.first?["file_name"]?.stringValue)
        XCTAssertEqual(Array(fileName.unicodeScalars), Array("シャイニーカラーズ - ざ.flac".unicodeScalars))
        XCTAssertEqual(harness.sleeps.values, [.seconds(1), .seconds(3)])

        harness.repository.cloudFailures = 3
        let failed = await harness.tools.callTool(named: "list_cloud_files", arguments: [:])
        XCTAssertEqual(failed?.isError, true)
        XCTAssertEqual(failed?.text, "Unable to load cloud files: 405: 操作频繁")
        XCTAssertEqual(harness.repository.cloudOffsets.count, 6)
    }

    @MainActor
    func testUploadToolQueuesFilesAndReportsTransferStatus() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MusicBox-mcp-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let songURL = directory.appendingPathComponent("song.mp3")
        let failingURL = directory.appendingPathComponent("fail.flac")
        let textURL = directory.appendingPathComponent("notes.txt")
        for url in [songURL, failingURL, textURL] {
            try Data("data".utf8).write(to: url)
        }

        let gate = UploadGate()
        var uploads: [(name: String, title: String?)] = []
        var failuresLeft = 1
        let transfers = TransferCenter(
            upload: { fileURL, title, _, _, progress in
                uploads.append((fileURL.lastPathComponent, title))
                if fileURL.lastPathComponent == "fail.flac" {
                    guard failuresLeft == 0 else {
                        failuresLeft -= 1
                        throw RequestError.Request("quota exceeded")
                    }
                    return 888
                }
                progress(TransferProgress(completedBytes: 2, totalBytes: 4, stage: .transferring))
                await gate.wait()
                return 777
            },
            download: { _, _ in }
        )
        let harness = try makeToolHarness(transfers: transfers)

        let queued = try await call(harness.tools, "upload_to_cloud", [
            "files": [
                ["file_path": .string("file://" + songURL.path), "title": "Song"],
                ["file_path": .string(textURL.path)],
                ["file_path": .string(failingURL.path)],
                ["title": "No path"],
            ],
        ])
        let jobIDs = try XCTUnwrap(queued["jobs"]?.arrayValue?.compactMap { $0["job_id"]?.stringValue })
        XCTAssertEqual(jobIDs.count, 2)
        XCTAssertEqual(queued["jobs"]?.arrayValue?.map { $0["file_name"] }, ["song.mp3", "fail.flac"])
        XCTAssertEqual(queued["rejected"]?.arrayValue?.map { $0["index"] }, [1, 3])
        XCTAssertEqual(
            queued["rejected"]?.arrayValue?.map { $0["error"] },
            ["notes.txt is not an audio file.", "file_path is required."]
        )
        XCTAssertEqual(transfers.jobs.map(\.id.uuidString), jobIDs)

        await waitUntil { transfers.jobs.first?.progress?.stage == .transferring }
        let running = try await call(
            harness.tools, "get_transfer_status", ["job_ids": .array((jobIDs + ["missing"]).map(MCPJSON.string))]
        )
        XCTAssertEqual(running["jobs"]?.arrayValue?.map { $0["state"] }, ["running", "waiting", "not_found"])
        XCTAssertEqual(running["jobs"]?.arrayValue?.first?["progress"]?["fraction"], .number(0.5))
        XCTAssertEqual(running["jobs"]?.arrayValue?.first?["cloud_song_id"], .null)
        XCTAssertEqual(running["all_finished"], false)

        gate.open()
        await waitUntil { !transfers.hasPendingJobs(in: .upload) }
        let finished = try await call(harness.tools, "get_transfer_status", [:])
        let finishedJobs = try XCTUnwrap(finished["jobs"]?.arrayValue)
        XCTAssertEqual(finishedJobs.map { $0["job_id"]?.stringValue }, jobIDs)
        XCTAssertEqual(finishedJobs.map { $0["state"] }, ["succeeded", "failed"])
        XCTAssertEqual(finishedJobs.map { $0["cloud_song_id"] }, [777, .null])
        XCTAssertEqual(finishedJobs.map { $0["error"] }, [.null, "quota exceeded"])
        XCTAssertEqual(finished["all_finished"], true)
        XCTAssertEqual(uploads.map(\.name), ["song.mp3", "fail.flac"])
        XCTAssertEqual(uploads.map(\.title), ["Song", nil])

        let requeued = try await call(harness.tools, "retry_transfers", [
            "job_ids": [.string(jobIDs[1]), .string(jobIDs[0]), "missing"],
        ])
        XCTAssertEqual(requeued["jobs"]?.arrayValue?.map { $0["state"] }, ["waiting", "succeeded", "not_found"])
        XCTAssertEqual(requeued["jobs"]?.arrayValue?.first?["error"], .null)
        await waitUntil { !transfers.hasPendingJobs(in: .upload) }
        XCTAssertEqual(transfers.jobs.map(\.id.uuidString), jobIDs, "Retries keep the job IDs")
        XCTAssertEqual(transfers.jobs.map(\.cloudSongID), [777, 888])
        XCTAssertEqual(uploads.map(\.name), ["song.mp3", "fail.flac", "fail.flac"])
        let emptyRetry = await harness.tools.callTool(named: "retry_transfers", arguments: ["job_ids": []])
        XCTAssertEqual(emptyRetry?.text, "job_ids must be a non-empty array of job IDs.")

        transfers.retry(transfers.jobs[0].id)
        await waitUntil { gate.isWaiting }
        let retried = try await call(harness.tools, "get_transfer_status", ["job_ids": [.string(jobIDs[0])]])
        XCTAssertEqual(retried["jobs"]?.arrayValue?.map { $0["state"] }, ["running"])
        XCTAssertEqual(retried["jobs"]?.arrayValue?.map { $0["cloud_song_id"] }, [.null])
        gate.open()
        await waitUntil { !transfers.hasPendingJobs(in: .upload) }
        transfers.clearFinished()
        let cleared = try await call(harness.tools, "get_transfer_status", ["job_ids": [.string(jobIDs[0])]])
        XCTAssertEqual(cleared["jobs"]?.arrayValue?.map { $0["state"] }, ["not_found"])
        XCTAssertEqual(cleared["all_finished"], true)
    }

    // MARK: - Controller and listener

    @MainActor
    func testControllerPersistsSettingsAndAppliesAuthorizationToRequests() async throws {
        let suiteName = "MCPServerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let controller = MCPServerController(tools: StubToolProvider(), serverVersion: "1", defaults: defaults)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.port, MCPServerController.defaultPort)
        XCTAssertEqual(controller.authHeaderName, "Authorization")
        XCTAssertTrue(controller.authHeaderValue.hasPrefix("Bearer "))
        XCTAssertEqual(controller.authHeaderValue.count, "Bearer ".count + 64)
        XCTAssertEqual(defaults.string(forKey: "MCPServer.authHeaderValue"), controller.authHeaderValue)

        controller.port = 80
        XCTAssertEqual(controller.port, MCPServerController.defaultPort)
        controller.port = 50_000
        controller.authHeaderName = "X-Key"
        controller.authHeaderValue = "abc"
        controller.isEnabled = true
        XCTAssertEqual(controller.status, .stopped, "The listener waits for activate()")

        let restored = MCPServerController(tools: StubToolProvider(), serverVersion: "1", defaults: defaults)
        XCTAssertTrue(restored.isEnabled)
        XCTAssertEqual(restored.port, 50_000)
        XCTAssertEqual(restored.endpointURL, "http://127.0.0.1:50000/mcp")

        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let unauthorized = await restored.respond(to: post(ping))
        XCTAssertEqual(unauthorized.status, 401)
        let authorized = await restored.respond(to: post(ping, headers: ["x-key": "abc"]))
        XCTAssertEqual(authorized.status, 200)

        restored.authHeaderValue = "  "
        XCTAssertNil(restored.authorization)
        let open = await restored.respond(to: post(ping))
        XCTAssertEqual(open.status, 200)

        let previousToken = controller.authHeaderValue
        controller.regenerateToken()
        XCTAssertNotEqual(controller.authHeaderValue, previousToken)
    }

    @MainActor
    func testLoopbackServerAnswersMCPRequestsOverHTTP() async throws {
        let endpoint = MCPEndpoint(tools: StubToolProvider(), serverVersion: "1")
        endpoint.authorization = { MCPEndpoint.Authorization(headerName: "Authorization", value: "Bearer t") }
        let running = expectation(description: "listener ready")
        let portBox = PortBox()
        let server = LocalHTTPServer(
            handler: { request in await endpoint.respond(to: request) },
            onStateChange: { state in
                if case .running(let port) = state {
                    portBox.port = port
                    running.fulfill()
                }
            }
        )
        server.start(port: 0)
        await fulfillment(of: [running], timeout: 5)
        defer { server.stop() }
        let port = try XCTUnwrap(portBox.port)

        let session = URLSession(configuration: .ephemeral)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer t", forHTTPHeaderField: "Authorization")

        for id in 1...2 {
            request.httpBody = Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"tools/list"}"#.utf8)
            let (data, response) = try await session.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let json = try MCPJSON.decode(data)
            XCTAssertEqual(json["id"], .integer(Int64(id)))
            XCTAssertEqual(json["result"]?["tools"]?.arrayValue?.count, 1)
        }

        request.setValue(nil, forHTTPHeaderField: "Authorization")
        let (_, unauthorized) = try await session.data(for: request)
        XCTAssertEqual((unauthorized as? HTTPURLResponse)?.statusCode, 401)
    }

    // MARK: - Helpers

    private func post(_ body: String, target: String = "/mcp", headers: [String: String] = [:]) -> HTTPRequest {
        var allHeaders = ["content-type": "application/json"]
        allHeaders.merge(headers) { _, new in new }
        return HTTPRequest(method: "POST", target: target, version: "HTTP/1.1", headers: allHeaders, body: Data(body.utf8))
    }

    @MainActor
    private func call(
        _ tools: MusicBoxMCPTools,
        _ name: String,
        _ arguments: [String: MCPJSON],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> MCPJSON {
        let optionalResult = await tools.callTool(named: name, arguments: arguments)
        let result = try XCTUnwrap(optionalResult, file: file, line: line)
        XCTAssertFalse(result.isError, result.text, file: file, line: line)
        return try XCTUnwrap(result.structuredContent, file: file, line: line)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }

    @MainActor
    private func makeToolHarness(
        transfers: TransferCenter? = nil
    ) throws -> ToolHarness {
        let suiteName = "MCPServerTests.tools.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        let repository = MCPRecordingRepository()
        let account = AccountStore(repository: repository, defaults: defaults)
        account.profile = CloudMusicApi.Profile(avatarUrl: "", nickname: "Tester", userId: 42)
        let sleeps = SleepRecorder()
        return ToolHarness(
            repository: repository,
            account: account,
            sleeps: sleeps,
            tools: MusicBoxMCPTools(
                repository: repository,
                account: account,
                transfers: transfers ?? TransferCenter(upload: { _, _, _, _, _ in nil }, download: { _, _ in }),
                retrySleep: { sleeps.values.append($0) }
            )
        )
    }
}

@MainActor
private struct ToolHarness {
    let repository: MCPRecordingRepository
    let account: AccountStore
    let sleeps: SleepRecorder
    let tools: MusicBoxMCPTools
}

@MainActor
private final class SleepRecorder {
    var values: [Duration] = []
}

@MainActor
private final class UploadGate {
    private var continuation: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { continuation != nil }

    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

private final class PortBox: @unchecked Sendable {
    var port: UInt16?
}

@MainActor
private final class StubToolProvider: MCPToolProvider {
    let tools = [
        MCPToolDefinition(
            name: "echo",
            title: "Echo",
            description: "Echo a value",
            inputSchema: ["type": "object"],
            annotations: ["readOnlyHint": true]
        ),
    ]

    func callTool(named name: String, arguments: [String: MCPJSON]) async -> MCPToolResult? {
        guard name == "echo" else { return nil }
        return .success(.object(arguments))
    }
}

@MainActor
private final class MCPRecordingRepository: AccountRepository, CatalogRepository, CloudRepository {
    struct Search: Equatable {
        let query: String
        let limit: Int
        let offset: Int
    }

    struct TrackUpdate {
        let operation: CloudMusicApi.PlaylistTracksOp
        let playlistID: UInt64
        let trackIDs: [UInt64]
    }

    struct Match {
        let userID: UInt64
        let songID: UInt64
        let adjustedSongID: UInt64
    }

    private(set) var searches: [Search] = []
    private(set) var createdPlaylists: [(name: String, isPrivate: Bool)] = []
    private(set) var trackUpdates: [TrackUpdate] = []
    private(set) var matches: [Match] = []
    private(set) var cloudOffsets: [Int] = []
    private(set) var playlistRequests: [(limit: Int, offset: Int)] = []
    var allCloudFiles: [CloudMusicApi.CloudFile] = []
    /// The next cloud list requests fail with this many errors before succeeding.
    var cloudFailures = 0
    var detail: (tracks: [CloudMusicApi.Song], trackIDs: [UInt64])?
    var songsByID: [UInt64: CloudMusicApi.Song] = [:]
    private(set) var detailRequests: [UInt64] = []
    private(set) var songRequests: [[UInt64]] = []
    private(set) var cachedReads: [Bool] = []

    func loginStatus() async -> CloudMusicApi.Profile? { nil }

    func userPlaylists(for userID: UInt64, limit: Int, offset: Int) async throws -> CloudMusicApi.PlaylistPage {
        playlistRequests.append((limit, offset))
        return CloudMusicApi.PlaylistPage(
            playlists: [
                makePlaylist(id: 900, name: "Mine", creatorID: userID, privacy: 10),
                makePlaylist(id: 901, name: "Subscribed", creatorID: 7, privacy: 0),
            ],
            hasMore: true
        )
    }

    func likedSongIDs(for _: UInt64) async -> [UInt64]? { nil }
    func setLiked(songID _: UInt64, liked _: Bool) async throws {}
    func setCookie(_: String) {}
    func currentCookie() -> String? { nil }
    func logout() async {}

    func recommendedResources() async -> [CloudMusicApi.RecommandPlaylistItem]? { nil }
    func searchSuggestions(for _: String) async -> [CloudMusicApi.SearchResult.Song]? { nil }

    func searchSongs(_ query: String, limit: Int, offset: Int) async -> [CloudMusicApi.SearchResult.Song]? {
        searches.append(Search(query: query, limit: limit, offset: offset))
        let artist = CloudMusicApi.SearchResult.Artist(img1v1: 0, img1v1Url: "", name: "Artist", id: 3)
        return [
            CloudMusicApi.SearchResult.Song(
                album: CloudMusicApi.SearchResult.Album(picId: 0, id: 5, name: "Album", artist: artist, publishTime: 0),
                alias: [],
                artists: [artist],
                duration: 215_400,
                id: 11,
                fee: .free,
                name: "Hello",
                mvid: 0,
                transNames: nil
            ),
        ]
    }

    func playlistDetail(id: UInt64, cached: Bool) async -> (tracks: [CloudMusicApi.Song], trackIDs: [UInt64])? {
        detailRequests.append(id)
        cachedReads.append(cached)
        return detail
    }

    func songs(ids: [UInt64], cached: Bool) async -> [CloudMusicApi.Song]? {
        songRequests.append(ids)
        cachedReads.append(cached)
        return ids.compactMap { songsByID[$0] }
    }

    func createPlaylist(name: String, isPrivate: Bool) async throws -> PlaylistDestination {
        createdPlaylists.append((name, isPrivate))
        return PlaylistDestination(id: 900, name: name)
    }

    func updatePlaylistTracks(
        _ operation: CloudMusicApi.PlaylistTracksOp,
        playlistID: UInt64,
        trackIDs: [UInt64]
    ) async throws {
        trackUpdates.append(TrackUpdate(operation: operation, playlistID: playlistID, trackIDs: trackIDs))
    }

    func cloudFiles(limit: Int, offset: Int) async throws -> [CloudMusicApi.CloudFile] {
        cloudOffsets.append(offset)
        if cloudFailures > 0 {
            cloudFailures -= 1
            throw RequestError.errorCode((405, "操作频繁"))
        }
        return Array(allCloudFiles.dropFirst(offset).prefix(limit))
    }

    func uploadCloudFile(
        _: URL,
        title _: String?,
        artist _: String?,
        album _: String?,
        progress _: @escaping TransferProgressHandler
    ) async throws -> UInt64? { nil }

    func matchCloudFile(userID: UInt64, songID: UInt64, adjustedSongID: UInt64) async throws {
        matches.append(Match(userID: userID, songID: songID, adjustedSongID: adjustedSongID))
    }
}

private func makePlaylist(id: UInt64, name: String, creatorID: UInt64, privacy: Int) -> CloudMusicApi.PlayListItem {
    CloudMusicApi.PlayListItem(
        subscribed: false,
        coverImgUrl: "",
        name: name,
        id: id,
        createTime: 0,
        userId: Int(creatorID),
        privacy: privacy,
        description: nil,
        creator: CloudMusicApi.Profile(avatarUrl: "", nickname: "", userId: creatorID),
        trackCount: 3,
        cloudTrackCount: 0
    )
}

private func makeSong(id: UInt64, cloudFileName: String? = nil) -> CloudMusicApi.Song {
    CloudMusicApi.Song(
        name: "Song \(id)",
        id: id,
        al: CloudMusicApi.Album(id: id * 10, name: "Album \(id)", pic: 0, picUrl: "", tns: []),
        ar: [CloudMusicApi.Artist(id: id, name: "Artist \(id)")],
        alia: [],
        tns: nil,
        fee: .free,
        originCoverType: 0,
        mv: 0,
        dt: 185_900,
        hr: nil,
        sq: nil,
        h: nil,
        m: nil,
        l: nil,
        publishTime: 0,
        pc: cloudFileName.map {
            CloudMusicApi.CloudMusic(alb: "", ar: "", br: 320_000, fn: $0, sn: "", uid: 42)
        }
    )
}

private func makeCloudFile(songID: UInt64, fileName: String, songName: String? = nil) -> CloudMusicApi.CloudFile {
    CloudMusicApi.CloudFile(
        fileName: fileName,
        fileSize: 1_024,
        matchType: songName == nil ? "unmatched" : "matched",
        pcId: songID,
        privateCloud: CloudMusicApi.CloudFile.PrivateCloud(songId: songID),
        // NetEase returns a simpleSong for every file; its id is the catalog song only once matched.
        simpleSong: CloudMusicApi.CloudFile.SimpleSong(
            id: songName == nil ? songID : songID + 10_000,
            name: songName,
            al: nil,
            ar: nil
        )
    )
}
