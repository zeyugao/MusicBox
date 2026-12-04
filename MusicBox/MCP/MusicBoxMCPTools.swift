import Foundation

/// MCP tools backed by the signed-in NetEase account. Uploads go through `TransferCenter`
/// so they appear in the Transfers screen like uploads started from the UI.
@MainActor
final class MusicBoxMCPTools: MCPToolProvider {
    typealias Repository = AccountRepository & CatalogRepository & CloudRepository

    private static let cloudPageSize = 200
    private static let cloudRetryDelays: [Duration] = [.seconds(1), .seconds(3)]
    private static let songDetailBatchSize = 500

    private let repository: any Repository
    private let account: AccountStore
    private let transfers: TransferCenter
    private let retrySleep: (Duration) async throws -> Void

    init(
        repository: any Repository,
        account: AccountStore,
        transfers: TransferCenter,
        retrySleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.repository = repository
        self.account = account
        self.transfers = transfers
        self.retrySleep = retrySleep
    }

    var tools: [MCPToolDefinition] { Self.definitions }

    static let definitions: [MCPToolDefinition] = [
        MCPToolDefinition(
            name: "search_songs",
            title: "Search Songs",
            description: "Search the NetEase Cloud Music catalog for songs. Returns song IDs for playlists and cloud matching.",
            inputSchema: objectSchema(
                properties: [
                    "query": ["type": "string", "description": "Song title, artist, album, or any keywords."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20],
                    "offset": ["type": "integer", "minimum": 0, "default": 0],
                ],
                required: ["query"]
            ),
            annotations: annotations(readOnly: true, openWorld: true)
        ),
        MCPToolDefinition(
            name: "list_playlists",
            title: "List Playlists",
            description: """
                List the signed-in user's created and subscribed playlists. Only playlists with owned=true can be \
                modified. When has_more is true, call again with offset increased by the number of playlists returned.
                """,
            inputSchema: objectSchema(
                properties: [
                    "limit": ["type": "integer", "minimum": 1, "maximum": 1_000, "default": 100],
                    "offset": ["type": "integer", "minimum": 0, "default": 0],
                ],
                required: []
            ),
            annotations: annotations(readOnly: true)
        ),
        MCPToolDefinition(
            name: "list_playlist_songs",
            title: "List Playlist Songs",
            description: """
                List a playlist's songs with their catalog song IDs, artists, album, duration, and whether the \
                user's cloud drive has a file matched to each song (in_cloud, with cloud_file_name). Pass \
                in_cloud=false to list only songs without a cloud file, then look for their files with \
                list_cloud_files and match them with match_cloud_song. NetEase can take about a minute to update \
                in_cloud after a match. When has_more is true, call again with offset increased by limit.
                """,
            inputSchema: objectSchema(
                properties: [
                    "playlist_id": ["type": "integer", "description": "Playlist ID from list_playlists."],
                    "in_cloud": [
                        "type": "boolean",
                        "description": "Return only songs with (true) or without (false) a matched cloud file.",
                    ],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 1_000, "default": 200],
                    "offset": ["type": "integer", "minimum": 0, "default": 0],
                ],
                required: ["playlist_id"]
            ),
            annotations: annotations(readOnly: true)
        ),
        MCPToolDefinition(
            name: "create_playlist",
            title: "Create Playlist",
            description: "Create a new playlist in the signed-in user's account.",
            inputSchema: objectSchema(
                properties: [
                    "name": ["type": "string", "description": "Playlist name."],
                    "private": ["type": "boolean", "default": false, "description": "Create a private playlist."],
                ],
                required: ["name"]
            ),
            annotations: annotations(readOnly: false)
        ),
        MCPToolDefinition(
            name: "add_songs_to_playlist",
            title: "Add Songs to Playlist",
            description: "Add catalog songs to a playlist owned by the signed-in user.",
            inputSchema: objectSchema(
                properties: [
                    "playlist_id": ["type": "integer", "description": "Playlist ID from list_playlists or create_playlist."],
                    "song_ids": [
                        "type": "array",
                        "items": ["type": "integer"],
                        "minItems": 1,
                        "description": "Song IDs from search_songs.",
                    ],
                ],
                required: ["playlist_id", "song_ids"]
            ),
            annotations: annotations(readOnly: false)
        ),
        MCPToolDefinition(
            name: "upload_to_cloud",
            title: "Upload to Cloud",
            description: """
                Queue local audio files on this Mac for upload to the user's NetEase music cloud drive and return \
                a job_id per file immediately. Uploads run one at a time in MusicBox's Transfers queue; poll \
                get_transfer_status for progress and each cloud_song_id. MusicBox is sandboxed and can read files \
                in ~/Music and ~/Downloads. Embedded tags take precedence over title, artist, and album.
                """,
            inputSchema: objectSchema(
                properties: [
                    "files": [
                        "type": "array",
                        "minItems": 1,
                        "items": objectSchema(
                            properties: [
                                "file_path": [
                                    "type": "string",
                                    "description": "Absolute path, ~/ path, or file:// URL of the audio file.",
                                ],
                                "title": ["type": "string", "description": "Fallback song title."],
                                "artist": ["type": "string", "description": "Fallback artist."],
                                "album": ["type": "string", "description": "Fallback album."],
                            ],
                            required: ["file_path"]
                        ),
                    ],
                ],
                required: ["files"]
            ),
            annotations: annotations(readOnly: false)
        ),
        MCPToolDefinition(
            name: "get_transfer_status",
            title: "Get Transfer Status",
            description: """
                Report the state and progress of uploads queued by upload_to_cloud. Poll until all_finished is \
                true, and requeue failed jobs with retry_transfers. cloud_song_id is the file's ID right after \
                upload; NetEase often matches new uploads by itself shortly afterward, which changes that ID, so \
                look the file up with list_cloud_files by file_name before matching it. Jobs stay available until \
                they are cleared in the Transfers screen or MusicBox quits.
                """,
            inputSchema: objectSchema(
                properties: [
                    "job_ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Job IDs from upload_to_cloud. Omit to list every upload job.",
                    ],
                ],
                required: []
            ),
            annotations: annotations(readOnly: true)
        ),
        MCPToolDefinition(
            name: "retry_transfers",
            title: "Retry Transfers",
            description: """
                Requeue failed or cancelled uploads under their existing job IDs. Returns the status of each \
                requested job; jobs in other states are left unchanged.
                """,
            inputSchema: objectSchema(
                properties: [
                    "job_ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "minItems": 1,
                        "description": "Job IDs from upload_to_cloud.",
                    ],
                ],
                required: ["job_ids"]
            ),
            annotations: annotations(readOnly: false, idempotent: true)
        ),
        MCPToolDefinition(
            name: "list_cloud_files",
            title: "List Cloud Files",
            description: """
                List songs in the user's music cloud drive with their cloud_song_id and match state. Matched \
                songs include the catalog matched_song_id. With query, filters by file name, song name, artist, \
                or album.
                """,
            inputSchema: objectSchema(
                properties: [
                    "query": ["type": "string", "description": "Case-insensitive filter."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                    "offset": ["type": "integer", "minimum": 0, "default": 0],
                ],
                required: []
            ),
            annotations: annotations(readOnly: true)
        ),
        MCPToolDefinition(
            name: "match_cloud_song",
            title: "Match Cloud Song",
            description: """
                Match a cloud drive song to a catalog song so it uses that song's metadata, lyrics, and artwork. \
                A song matched to the wrong catalog song can be matched again directly. Matching changes the \
                file's cloud_song_id to song_id. To verify, find the file with list_cloud_files (query by file \
                name) and check that matched_song_id equals song_id.
                """,
            inputSchema: objectSchema(
                properties: [
                    "cloud_song_id": ["type": "integer", "description": "Current cloud_song_id from list_cloud_files."],
                    "song_id": ["type": "integer", "description": "Catalog song ID from search_songs."],
                ],
                required: ["cloud_song_id", "song_id"]
            ),
            annotations: annotations(readOnly: false, destructive: true, idempotent: true)
        ),
        MCPToolDefinition(
            name: "unmatch_cloud_song",
            title: "Unmatch Cloud Song",
            description: """
                Remove the catalog match from a cloud drive song so it uses its own file metadata. The file's \
                cloud_song_id returns to its upload ID.
                """,
            inputSchema: objectSchema(
                properties: [
                    "cloud_song_id": ["type": "integer", "description": "cloud_song_id from list_cloud_files."],
                ],
                required: ["cloud_song_id"]
            ),
            annotations: annotations(readOnly: false, destructive: true, idempotent: true)
        ),
    ]

    func callTool(named name: String, arguments: [String: MCPJSON]) async -> MCPToolResult? {
        let arguments = ToolArguments(arguments)
        do {
            switch name {
            case "search_songs": return try await searchSongs(arguments)
            case "list_playlists": return try await listPlaylists(arguments)
            case "list_playlist_songs": return try await listPlaylistSongs(arguments)
            case "create_playlist": return try await createPlaylist(arguments)
            case "add_songs_to_playlist": return try await addSongsToPlaylist(arguments)
            case "upload_to_cloud": return try uploadToCloud(arguments)
            case "get_transfer_status": return try transferStatus(arguments)
            case "retry_transfers": return try retryTransfers(arguments)
            case "list_cloud_files": return try await listCloudFiles(arguments)
            case "match_cloud_song": return try await matchCloudSong(arguments)
            case "unmatch_cloud_song": return try await unmatchCloudSong(arguments)
            default: return nil
            }
        } catch let error as ToolError {
            return .failure(error.message)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    // MARK: - Tools

    private func searchSongs(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let query = try arguments.requiredString("query")
        let limit = try arguments.integer("limit", default: 20, in: 1...100)
        let offset = try arguments.integer("offset", default: 0, in: 0...100_000)
        guard let songs = await repository.searchSongs(query, limit: limit, offset: offset) else {
            throw ToolError("Search failed. Check the network connection and try again.")
        }
        return .success([
            "songs": .array(songs.map(Self.songJSON)),
            "offset": MCPJSON(offset),
        ])
    }

    private func listPlaylists(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let limit = try arguments.integer("limit", default: 100, in: 1...1_000)
        let offset = try arguments.integer("offset", default: 0, in: 0...1_000_000)
        let profile = try requireProfile()
        let page = try await repository.userPlaylists(for: profile.userId, limit: limit, offset: offset)
        return .success([
            "user_id": MCPJSON(profile.userId),
            "offset": MCPJSON(offset),
            "has_more": .bool(page.hasMore),
            "playlists": .array(page.playlists.map { playlist -> MCPJSON in
                [
                    "id": MCPJSON(playlist.id),
                    "name": .string(playlist.name),
                    "track_count": playlist.trackCount.map(MCPJSON.init) ?? .null,
                    "owned": .bool(playlist.creator.userId == profile.userId),
                    "private": .bool(playlist.privacy == 10),
                ]
            }),
        ])
    }

    private func listPlaylistSongs(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let playlistID = try arguments.identifier("playlist_id")
        let inCloud = try arguments.optionalBool("in_cloud")
        let limit = try arguments.integer("limit", default: 200, in: 1...1_000)
        let offset = try arguments.integer("offset", default: 0, in: 0...1_000_000)
        _ = try requireProfile()
        guard let detail = await repository.playlistDetail(id: playlistID, cached: false) else {
            throw ToolError("Unable to load playlist \(playlistID).")
        }

        // Without a filter only the requested page needs song details; a filter needs every song.
        let neededIDs = inCloud == nil ? Array(detail.trackIDs.dropFirst(offset).prefix(limit)) : detail.trackIDs
        var songsByID = Dictionary(detail.tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let missingIDs = neededIDs.filter { songsByID[$0] == nil }
        for start in stride(from: 0, to: missingIDs.count, by: Self.songDetailBatchSize) {
            let batch = Array(missingIDs[start..<min(start + Self.songDetailBatchSize, missingIDs.count)])
            guard let songs = await repository.songs(ids: batch, cached: false) else {
                throw ToolError("Unable to load song details for playlist \(playlistID).")
            }
            for song in songs where songsByID[song.id] == nil {
                songsByID[song.id] = song
            }
            try Task.checkCancellation()
        }
        let songs = neededIDs.compactMap { songsByID[$0] }

        let page: [CloudMusicApi.Song]
        let totalResults: Int
        if let inCloud {
            let filtered = songs.filter { ($0.pc != nil) == inCloud }
            page = Array(filtered.dropFirst(offset).prefix(limit))
            totalResults = filtered.count
        } else {
            page = songs
            totalResults = detail.trackIDs.count
        }
        return .success([
            "playlist_id": MCPJSON(playlistID),
            "total_songs": MCPJSON(detail.trackIDs.count),
            "total_results": MCPJSON(totalResults),
            "offset": MCPJSON(offset),
            "has_more": .bool(offset + limit < totalResults),
            "songs": .array(page.map(Self.playlistSongJSON)),
        ])
    }

    private func createPlaylist(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let name = try arguments.requiredString("name")
        let isPrivate = try arguments.bool("private", default: false)
        _ = try requireProfile()
        let playlist = try await repository.createPlaylist(name: name, isPrivate: isPrivate)
        await account.refreshPlaylists()
        return .success([
            "playlist": [
                "id": MCPJSON(playlist.id),
                "name": .string(playlist.name),
                "private": .bool(isPrivate),
            ],
        ])
    }

    private func addSongsToPlaylist(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let playlistID = try arguments.identifier("playlist_id")
        let songIDs = try arguments.identifiers("song_ids")
        _ = try requireProfile()
        try await repository.updatePlaylistTracks(.add, playlistID: playlistID, trackIDs: songIDs)
        await account.refreshPlaylists()
        return .success([
            "playlist_id": MCPJSON(playlistID),
            "added_song_ids": .array(songIDs.map(MCPJSON.init)),
        ])
    }

    private func uploadToCloud(_ arguments: ToolArguments) throws -> MCPToolResult {
        let files = try arguments.objects("files")
        _ = try requireProfile()

        var queued: [MCPJSON] = []
        var rejected: [(index: Int, path: String?, error: String)] = []
        for (index, file) in files.enumerated() {
            var path: String?
            do {
                let rawPath = try file.requiredString("file_path")
                path = rawPath
                let fileURL = try Self.resolveFileURL(rawPath)
                let title = try file.optionalString("title")
                let artist = try file.optionalString("artist")
                let album = try file.optionalString("album")
                try Self.validateUploadFile(fileURL)
                let jobID = transfers.enqueueUpload(fileURL: fileURL, title: title, artist: artist, album: album)
                queued.append([
                    "job_id": .string(jobID.uuidString),
                    "file_path": MCPJSON(path),
                    "file_name": .string(fileURL.lastPathComponent.precomposedStringWithCanonicalMapping),
                ])
            } catch let error as ToolError {
                rejected.append((index, path, error.message))
            }
        }

        guard !queued.isEmpty else {
            let reasons = rejected.map { rejection in
                let label = "files[\(rejection.index)]" + (rejection.path.map { " \($0)" } ?? "")
                return "\(label): \(rejection.error)"
            }
            throw ToolError((["No files were queued."] + reasons).joined(separator: "\n"))
        }
        return .success([
            "jobs": .array(queued),
            "rejected": .array(rejected.map { rejection -> MCPJSON in
                [
                    "index": MCPJSON(rejection.index),
                    "file_path": MCPJSON(rejection.path),
                    "error": .string(rejection.error),
                ]
            }),
        ])
    }

    private func transferStatus(_ arguments: ToolArguments) throws -> MCPToolResult {
        let statuses: [MCPJSON]
        if let requestedIDs = try arguments.optionalStrings("job_ids") {
            statuses = transferStatuses(for: requestedIDs)
        } else {
            statuses = transfers.jobs.filter { $0.direction == .upload }.map(Self.transferJSON)
        }
        let allFinished = statuses.allSatisfy { status in
            !["waiting", "running"].contains(status["state"]?.stringValue ?? "")
        }
        return .success(["jobs": .array(statuses), "all_finished": .bool(allFinished)])
    }

    private func retryTransfers(_ arguments: ToolArguments) throws -> MCPToolResult {
        guard let requestedIDs = try arguments.optionalStrings("job_ids"), !requestedIDs.isEmpty else {
            throw ToolError("job_ids must be a non-empty array of job IDs.")
        }
        for job in uploadJobs(for: requestedIDs).compactMap(\.self) {
            switch job.phase {
            case .failed, .cancelled:
                transfers.retry(job.id)
            case .waiting, .running, .succeeded:
                break
            }
        }
        return .success(["jobs": .array(transferStatuses(for: requestedIDs))])
    }

    private func uploadJobs(for requestedIDs: [String]) -> [TransferJob?] {
        let jobsByID = Dictionary(
            uniqueKeysWithValues: transfers.jobs.filter { $0.direction == .upload }.map { ($0.id, $0) }
        )
        return requestedIDs.map { UUID(uuidString: $0).flatMap { jobsByID[$0] } }
    }

    private func transferStatuses(for requestedIDs: [String]) -> [MCPJSON] {
        zip(requestedIDs, uploadJobs(for: requestedIDs)).map { requestedID, job in
            job.map(Self.transferJSON) ?? ["job_id": .string(requestedID), "state": "not_found"]
        }
    }

    private func listCloudFiles(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let query = try arguments.optionalString("query")?.lowercased()
        let limit = try arguments.integer("limit", default: 50, in: 1...200)
        let offset = try arguments.integer("offset", default: 0, in: 0...1_000_000)
        _ = try requireProfile()

        guard let query else {
            let files = try await cloudFiles(limit: limit, offset: offset)
            return .success([
                "files": .array(files.map(Self.cloudFileJSON)),
                "offset": MCPJSON(offset),
                "has_more": .bool(files.count == limit),
            ])
        }

        var matches: [CloudMusicApi.CloudFile] = []
        var pageOffset = 0
        var hasMorePages = true
        while hasMorePages, matches.count <= offset + limit {
            let page = try await cloudFiles(limit: Self.cloudPageSize, offset: pageOffset)
            matches.append(contentsOf: page.filter { Self.cloudFile($0, matches: query) })
            pageOffset += page.count
            hasMorePages = page.count == Self.cloudPageSize
            try Task.checkCancellation()
        }
        let pageEnd = min(matches.count, offset + limit)
        let selected = offset < pageEnd ? Array(matches[offset..<pageEnd]) : []
        return .success([
            "files": .array(selected.map(Self.cloudFileJSON)),
            "offset": MCPJSON(offset),
            "has_more": .bool(matches.count > offset + limit),
        ])
    }

    private func matchCloudSong(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let cloudSongID = try arguments.identifier("cloud_song_id")
        let songID = try arguments.identifier("song_id")
        let profile = try requireProfile()
        try await repository.matchCloudFile(userID: profile.userId, songID: cloudSongID, adjustedSongID: songID)
        return .success([
            "cloud_song_id": MCPJSON(cloudSongID),
            "matched_song_id": MCPJSON(songID),
        ])
    }

    private func unmatchCloudSong(_ arguments: ToolArguments) async throws -> MCPToolResult {
        let cloudSongID = try arguments.identifier("cloud_song_id")
        let profile = try requireProfile()
        try await repository.matchCloudFile(userID: profile.userId, songID: cloudSongID, adjustedSongID: 0)
        return .success(["cloud_song_id": MCPJSON(cloudSongID), "matched": false])
    }

    // MARK: - Helpers

    /// NetEase intermittently fails cloud list requests, and a filtered listing reads every page.
    private func cloudFiles(limit: Int, offset: Int) async throws -> [CloudMusicApi.CloudFile] {
        var retryDelays = Self.cloudRetryDelays[...]
        while true {
            do {
                return try await repository.cloudFiles(limit: limit, offset: offset)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard let delay = retryDelays.popFirst() else {
                    throw ToolError("Unable to load cloud files: \(error.localizedDescription)")
                }
                try await retrySleep(delay)
            }
        }
    }

    private func requireProfile() throws -> CloudMusicApi.Profile {
        guard let profile = account.profile else {
            throw ToolError("MusicBox is not signed in to NetEase Cloud Music. Sign in from the MusicBox app first.")
        }
        return profile
    }

    static func resolveFileURL(_ path: String) throws -> URL {
        if path.hasPrefix("file://") {
            guard let url = URL(string: path), url.isFileURL else {
                throw ToolError("file_path is not a valid file URL.")
            }
            return url.standardizedFileURL
        }
        var expanded = path
        if expanded == "~" || expanded.hasPrefix("~/") {
            expanded = realHomeDirectory() + expanded.dropFirst()
        }
        guard expanded.hasPrefix("/") else {
            throw ToolError("file_path must be an absolute path.")
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }

    private static func validateUploadFile(_ fileURL: URL) throws {
        var isDirectory: ObjCBool = false
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path, isDirectory: &isDirectory),
            fileManager.isReadableFile(atPath: fileURL.path)
        else {
            throw ToolError(
                "MusicBox cannot read \(fileURL.path). The file must exist and be inside ~/Music or ~/Downloads."
            )
        }
        guard !isDirectory.boolValue else {
            throw ToolError("\(fileURL.path) is a directory, not an audio file.")
        }
        guard !TransferFileSelection.audioURLs(from: [fileURL]).isEmpty else {
            throw ToolError("\(fileURL.lastPathComponent) is not an audio file.")
        }
    }

    /// The sandbox redirects `NSHomeDirectory()` into the app container; `~` should mean the user's home.
    private static func realHomeDirectory() -> String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return String(cString: directory)
        }
        return NSHomeDirectory()
    }

    private static func songJSON(_ song: CloudMusicApi.SearchResult.Song) -> MCPJSON {
        var object: [String: MCPJSON] = [
            "id": MCPJSON(song.id),
            "name": .string(song.name),
            "artists": .array(song.artists.map { .string($0.name) }),
            "album": .string(song.album.name),
            "album_id": MCPJSON(song.album.id),
            "duration_seconds": .integer(song.duration / 1_000),
        ]
        if !song.alias.isEmpty {
            object["aliases"] = .array(song.alias.map(MCPJSON.string))
        }
        return .object(object)
    }

    private static func playlistSongJSON(_ song: CloudMusicApi.Song) -> MCPJSON {
        var object: [String: MCPJSON] = [
            "id": MCPJSON(song.id),
            "name": .string(song.name),
            "artists": .array(song.ar.compactMap(\.name).map(MCPJSON.string)),
            "album": MCPJSON(song.al.name),
            "album_id": MCPJSON(song.al.id),
            "duration_seconds": .integer(song.dt / 1_000),
            "in_cloud": .bool(song.pc != nil),
            "cloud_file_name": MCPJSON(song.pc?.fn.precomposedStringWithCanonicalMapping),
        ]
        let aliases = song.alia + (song.tns ?? [])
        if !aliases.isEmpty {
            object["aliases"] = .array(aliases.map(MCPJSON.string))
        }
        return .object(object)
    }

    private static func transferJSON(_ job: TransferJob) -> MCPJSON {
        let state: String
        var error = MCPJSON.null
        switch job.phase {
        case .waiting: state = "waiting"
        case .running: state = "running"
        case .succeeded: state = "succeeded"
        case .cancelled: state = "cancelled"
        case .failed(let message):
            state = "failed"
            error = .string(message)
        }
        let progress: MCPJSON = job.progress.map { progress in
            let stage: String = switch progress.stage {
            case .preparing: "preparing"
            case .transferring: "transferring"
            case .finalizing: "finalizing"
            }
            return [
                "stage": .string(stage),
                "completed_bytes": .integer(progress.completedBytes),
                "total_bytes": progress.totalBytes.map(MCPJSON.integer) ?? .null,
                "fraction": progress.fraction.map(MCPJSON.number) ?? .null,
            ]
        } ?? .null
        return [
            "job_id": .string(job.id.uuidString),
            "file_name": .string(job.name.precomposedStringWithCanonicalMapping),
            "state": .string(state),
            "progress": progress,
            "cloud_song_id": job.cloudSongID.map(MCPJSON.init) ?? .null,
            "error": error,
        ]
    }

    private static func cloudFileJSON(_ file: CloudMusicApi.CloudFile) -> MCPJSON {
        [
            "cloud_song_id": MCPJSON(file.privateCloud.songId),
            // Names uploaded from file URLs are stored decomposed (NFD); report them composed.
            "file_name": .string(file.fileName.precomposedStringWithCanonicalMapping),
            "file_size_bytes": .integer(file.fileSize),
            "matched": .bool(file.isMatched),
            "matched_song_id": file.isMatched ? file.simpleSong?.id.map(MCPJSON.init) ?? .null : .null,
            "song_name": MCPJSON(file.simpleSong?.name?.precomposedStringWithCanonicalMapping),
            "artists": .array(
                (file.simpleSong?.ar ?? []).compactMap(\.name).map { .string($0.precomposedStringWithCanonicalMapping) }
            ),
            "album": MCPJSON(file.simpleSong?.al?.name?.precomposedStringWithCanonicalMapping),
        ]
    }

    private static func cloudFile(_ file: CloudMusicApi.CloudFile, matches query: String) -> Bool {
        let fields = [file.fileName, file.simpleSong?.name, file.simpleSong?.al?.name]
            + (file.simpleSong?.ar ?? []).map(\.name)
        return fields.contains { $0?.lowercased().contains(query) == true }
    }

    private static func objectSchema(properties: [String: MCPJSON], required: [String]) -> MCPJSON {
        [
            "type": "object",
            "properties": .object(properties),
            "required": .array(required.map(MCPJSON.string)),
            "additionalProperties": false,
        ]
    }

    private static func annotations(
        readOnly: Bool,
        destructive: Bool = false,
        idempotent: Bool = false,
        openWorld: Bool = false
    ) -> MCPJSON {
        var object: [String: MCPJSON] = [
            "readOnlyHint": .bool(readOnly),
            "openWorldHint": .bool(openWorld),
        ]
        if !readOnly {
            object["destructiveHint"] = .bool(destructive)
            object["idempotentHint"] = .bool(idempotent)
        }
        return .object(object)
    }
}

struct ToolError: Error, Equatable {
    let message: String

    init(_ message: String) {
        self.message = message
    }
}

private struct ToolArguments {
    private let values: [String: MCPJSON]

    init(_ values: [String: MCPJSON]) {
        self.values = values
    }

    func requiredString(_ key: String) throws -> String {
        guard let value = try optionalString(key) else {
            throw ToolError("\(key) is required.")
        }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = values[key], value != .null else { return nil }
        guard let string = value.stringValue else {
            throw ToolError("\(key) must be a string.")
        }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func integer(_ key: String, default defaultValue: Int, in range: ClosedRange<Int>) throws -> Int {
        guard let value = values[key], value != .null else { return defaultValue }
        guard let integer = value.integerValue.flatMap({ Int(exactly: $0) }), range.contains(integer) else {
            throw ToolError("\(key) must be an integer from \(range.lowerBound) to \(range.upperBound).")
        }
        return integer
    }

    func optionalStrings(_ key: String) throws -> [String]? {
        guard let value = values[key], value != .null else { return nil }
        guard let array = value.arrayValue else {
            throw ToolError("\(key) must be an array of strings.")
        }
        var seen = Set<String>()
        var strings: [String] = []
        for element in array {
            guard let string = element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw ToolError("\(key) must contain only strings.")
            }
            if seen.insert(string).inserted {
                strings.append(string)
            }
        }
        return strings
    }

    func objects(_ key: String) throws -> [ToolArguments] {
        guard let array = values[key]?.arrayValue, !array.isEmpty else {
            throw ToolError("\(key) must be a non-empty array of objects.")
        }
        return try array.map { element in
            guard let object = element.objectValue else {
                throw ToolError("\(key) must contain only objects.")
            }
            return ToolArguments(object)
        }
    }

    func bool(_ key: String, default defaultValue: Bool) throws -> Bool {
        try optionalBool(key) ?? defaultValue
    }

    func optionalBool(_ key: String) throws -> Bool? {
        guard let value = values[key], value != .null else { return nil }
        guard let bool = value.boolValue else {
            throw ToolError("\(key) must be a boolean.")
        }
        return bool
    }

    func identifier(_ key: String) throws -> UInt64 {
        guard let value = values[key], value != .null else {
            throw ToolError("\(key) is required.")
        }
        guard let identifier = Self.identifier(from: value) else {
            throw ToolError("\(key) must be a positive integer ID.")
        }
        return identifier
    }

    func identifiers(_ key: String) throws -> [UInt64] {
        guard let array = values[key]?.arrayValue, !array.isEmpty else {
            throw ToolError("\(key) must be a non-empty array of IDs.")
        }
        var seen = Set<UInt64>()
        var identifiers: [UInt64] = []
        for value in array {
            guard let identifier = Self.identifier(from: value) else {
                throw ToolError("\(key) must contain only positive integer IDs.")
            }
            if seen.insert(identifier).inserted {
                identifiers.append(identifier)
            }
        }
        return identifiers
    }

    private static func identifier(from value: MCPJSON) -> UInt64? {
        let identifier: UInt64?
        switch value {
        case .string(let string):
            identifier = UInt64(string.trimmingCharacters(in: .whitespaces))
        default:
            identifier = value.integerValue.flatMap { UInt64(exactly: $0) }
        }
        guard let identifier, identifier > 0 else { return nil }
        return identifier
    }
}
