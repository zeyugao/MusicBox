# 用 MCP 补全歌单的云盘文件

目标：让一个网易云歌单里的每首歌都有已匹配的云盘文件。流程由 agent 通过 MusicBox 的 MCP 工具完成，下载由 [CloudMusicDownloader](https://github.com/zeyugao/CloudMusicDownloader) 完成。

```
list_playlist_songs(in_cloud=false) ─► 导出链接 ─► 下载 ─► 放到 ~/Downloads
        ▲                                                     │
        │                                                     ▼
   核对 / 修正匹配 ◄── get_transfer_status ◄── upload_to_cloud
```

## 准备

### MusicBox

1. 打开 MusicBox 并登录。
2. 侧边栏「设置」→「MCP 服务」，打开「启用 MCP 服务」。默认端口 `47321`，鉴权 Header 默认是 `Authorization: Bearer <令牌>`。
3. 点「复制客户端配置」，把配置加入 agent 的 MCP 客户端：

   ```json
   {
     "mcpServers": {
       "musicbox": {
         "type": "http",
         "url": "http://127.0.0.1:47321/mcp",
         "headers": { "Authorization": "Bearer <令牌>" }
       }
     }
   }
   ```

Debug 版和正式版共用同一份设置，同一时间只有一个实例能监听这个端口。服务只监听本机回环地址。

### 下载器

- `~/Code/CloudMusicDownloader/config.toml` 填好 Telegram 的 `api_id`、`api_hash`、`session_string` 和 `bot`。
- MusicBox 在沙盒里只能读 `~/Music` 和 `~/Downloads`。把下载目录设到 `~/Downloads` 下面，就不用再搬文件：

  ```toml
  [download]
  output_dir = "/Users/<用户名>/Downloads/CloudMusicDownloader"
  ```

## 工具一览

| 工具 | 用途 |
|---|---|
| `list_playlists` | 找歌单 ID。只有 `owned=true` 的歌单能修改。 |
| `list_playlist_songs` | 列出歌单歌曲：`id`、名称、歌手、专辑、时长、`in_cloud`、`cloud_file_name`。`in_cloud=false` 只返回没有云盘文件的歌。 |
| `search_songs` | 在曲库里搜歌，拿歌曲 ID。 |
| `upload_to_cloud` | 把本地文件加入上传队列，立即返回每个文件的 `job_id`。 |
| `get_transfer_status` | 查询上传进度、结果和 `cloud_song_id`。 |
| `retry_transfers` | 用原来的 `job_id` 重新排队失败或取消的上传。 |
| `list_cloud_files` | 列出云盘文件：`cloud_song_id`、`file_name`、`matched`、`matched_song_id`。`query` 按文件名、歌名、歌手、专辑做子串匹配。 |
| `match_cloud_song` | 把云盘文件匹配到曲库歌曲。 |
| `unmatch_cloud_song` | 取消匹配。 |

## 流程

### 1. 找出缺云盘文件的歌

1. `list_playlists(limit=1000)`，按名字找到歌单 ID。
2. `list_playlist_songs(playlist_id=<ID>, in_cloud=false, limit=1000)`。`total_results` 就是要补的数量。

可以先用 `list_cloud_files(query=<歌名>)` 看云盘里是否已有对应文件。一个云盘文件只能匹配一首歌：已匹配到另一首歌（例如同曲不同专辑）的文件不能共用，仍然要下载。

### 2. 导出链接

每行一个链接，格式 `https://music.163.com/#/song?id=<歌曲 ID>`，写到下载器目录里的 `links.txt`（已被 `.gitignore` 忽略）：

```
https://music.163.com/#/song?id=557583210
https://music.163.com/#/song?id=2020880853
```

### 3. 下载

```sh
cd ~/Code/CloudMusicDownloader
uv run cloud-music-downloader --links ./links.txt | tee download.log
```

- 日志里 `[i/n] send: <链接>` 后面的 `downloaded: <路径>` 就是这首歌的文件，靠它把歌曲 ID 对应到文件。
- `skipped: bot reported failure` 表示 bot 拿不到这首歌，会继续下一条。
- 超时会让整个下载停止。把没处理的链接留在 `links.txt` 里再跑一次。
- 文件名格式不固定，有时只有歌手没有歌名；扩展名也可能和实际格式不符。MusicBox 上传时按文件内容识别格式，不需要改名。

如果下载目录不在 `~/Downloads` 下，把这次下载的文件硬链接进去（不占额外空间，删除其中一个不影响另一个）：

```sh
mkdir -p ~/Downloads/CloudMusicDownloader
sed -n 's/^  downloaded: //p' download.log | while IFS= read -r file; do
  ln "$file" ~/Downloads/CloudMusicDownloader/
done
```

### 4. 上传

一次调用把所有文件加入队列：

```json
upload_to_cloud({
  "files": [
    {"file_path": "~/Downloads/CloudMusicDownloader/シャイニーカラーズ - Spread the Wings!!.mp3"},
    {"file_path": "~/Downloads/CloudMusicDownloader/S.E.M - Study Equal Magic!.flac"}
  ]
})
```

- 返回的 `jobs` 里有 `job_id`、`file_path`、`file_name`；读不到或不是音频的文件进 `rejected`，不影响其他文件。
- 上传在 MusicBox 的「传输」页里逐个执行，也能在那里看到进度。

### 5. 等待上传完成

每 10–30 秒调用一次 `get_transfer_status(job_ids=[...])`，直到 `all_finished` 为 `true`。

- 网易云还在处理文件时会返回 `404 … uploadStatus: 9`。MusicBox 会自动等 5、15、30 秒重试；仍然失败就稍后调用 `retry_transfers(job_ids=[...])`。
- 其他失败看 `error` 字段，处理后同样用 `retry_transfers`。

### 6. 核对和修正匹配

上传完成后网易云会自动匹配大部分文件，但会出现匹配到同曲不同专辑、或者没有匹配的情况。

1. 等一分钟左右，再调用 `list_playlist_songs(playlist_id=<ID>, in_cloud=false)`。
2. 对每首仍然缺失的歌，用上传时的文件名查云盘条目：`list_cloud_files(query=<file_name>)`。
3. 按条目状态处理：

   | 条目状态 | 处理 |
   |---|---|
   | `matched_song_id` 等于歌曲 ID | 已匹配正确，网易云还没同步到歌单，稍等再查。 |
   | `matched_song_id` 是别的歌 | `match_cloud_song(cloud_song_id=<条目当前 ID>, song_id=<歌曲 ID>)`，不需要先取消匹配。 |
   | `matched=false` | 同上，直接匹配。 |
   | 没有条目 | 上传没成功，回到第 5 步。 |

4. 再调用一次 `list_playlist_songs(in_cloud=false)`，`total_results` 为 `0` 就完成了。

## 需要知道的行为

- **匹配会改变云盘文件的 ID。** 匹配后 `cloud_song_id` 变成目标歌曲 ID，取消匹配后恢复为上传时的 ID。所以 `get_transfer_status` 给的 `cloud_song_id` 在网易云自动匹配后就过时了，匹配前一定要用 `list_cloud_files` 重新查当前 ID。
- **同曲不同版本很常见。** 自动匹配经常选中同名歌曲的另一张专辑（单曲、精选集、旧版本）。判断标准是 `matched_song_id` 是否等于歌单里的歌曲 ID，不是歌名是否相同。
- **`in_cloud` 有延迟。** 网易云更新歌单里的云盘状态大约需要一分钟。`list_playlist_songs` 本身不走缓存。
- **文件名统一为 NFC。** 工具返回的名字都是 NFC，带浊点的日文名（ズ、ギ、ざ）可以直接和本地文件名做精确比较；`query` 两种形式都能匹配。

## 排错

| 现象 | 原因和处理 |
|---|---|
| `MusicBox cannot read … inside ~/Music or ~/Downloads` | 沙盒限制。把文件放到 `~/Downloads` 下，见第 3 步。 |
| `404 … uploadStatus: 9` | 网易云还在处理文件，自动重试后仍失败就稍后 `retry_transfers`。 |
| `NOS upload failed with HTTP 504` | 存储服务超时。用 `file <路径>` 确认文件是正常音频后 `retry_transfers`。 |
| `Unable to load cloud files: …` | 网易云接口临时失败，MusicBox 已重试两次，稍后再调用。冒号后面是网易云返回的原因。 |
| 匹配后 `in_cloud` 仍是 `false` | 等一分钟再查；`list_cloud_files` 里该条目的 `matched_song_id` 已经正确就说明匹配成功。 |
| `list_cloud_files` 返回 `isError` 且提示未登录 | 在 MusicBox 里重新登录。 |

## 给 agent 的提示词

> 使用 MusicBox MCP，把歌单「<歌单名>」里没有云盘文件的歌补全：
> 1. 用 `list_playlist_songs(in_cloud=false)` 找出缺失的歌，把链接 `https://music.163.com/#/song?id=<ID>` 写进 `~/Code/CloudMusicDownloader/links.txt`。
> 2. 在 `~/Code/CloudMusicDownloader` 运行 `uv run cloud-music-downloader --links ./links.txt | tee download.log`，用日志对应歌曲 ID 和文件。文件不在 `~/Downloads` 下就先硬链接过去。
> 3. 用 `upload_to_cloud` 一次上传全部文件，`get_transfer_status` 轮询到 `all_finished`，失败的用 `retry_transfers`。
> 4. 等一分钟后再查 `list_playlist_songs(in_cloud=false)`；对仍缺失的歌，用 `list_cloud_files(query=<文件名>)` 找到当前条目，`matched_song_id` 不等于歌曲 ID 就 `match_cloud_song`。
> 5. 直到 `in_cloud=false` 的结果为 0，最后汇报每首歌的处理结果。

## 参考：「偶像大师」歌单（2026-12-04）

| 项目 | 结果 |
|---|---|
| 歌单 | 33 首，32 首没有云盘文件 |
| 下载 | 32 首全部成功 |
| 上传 | 32 个文件、1.3 GB，逐个上传约 23 分钟；首次 6 个失败：5 个 `uploadStatus: 9` 重新上传后成功，1 个 FLAC 被标成 `.mp3` 的文件改用正确扩展名后成功（这两种情况现在都由 MusicBox 自动处理） |
| 自动匹配 | 25 首正确，6 首匹配到同曲其他专辑，1 首未匹配 |
| 手动修正 | 7 首 `match_cloud_song`，最终 33/33 |
