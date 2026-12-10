# NetSync 性能与数据安全方案

- 仓库：`/Users/lvhao/workspace/net-sync`（本工作区 `feat/netsync-perf`，基线 `9aa0b57`）
- 日期：2026-12-10
- 角色：架构（方案）
- 范围：macOS Swift App（`macapp/`）、Python CLI 服务（`mac_server.py`）、Android（`android/`）三端
- 本文只出方案与验收标准，不含业务代码。文中的行号基于 `9aa0b57`。

---

## 0. 结论摘要

1. **先修数据安全，再谈性能。** 忽略规则不一致不是“体验问题”：实测手机端会把 `.git/config`、`node_modules/x/index.js` 上传，下一轮清单里没有它们，`SyncEngine` 走 `r == null && b != null` 分支把手机本地文件删掉（Mac 上原文件还在，手机侧仓库被破坏）。同理，Unicode 文件名会被 NFC/NFD 差异触发一次“下载新文件 + 删除旧文件”。
2. **三项都成立，但交接描述有几处偏差**：Python 的哈希缓存没有 PUT/DELETE 失效（实测同尺寸同 mtime 改写后仍返回旧哈希）；Swift 缺 `Content-Length` 时不是“等不到就挂着”，而是按 0 处理把目标文件截成 0 字节并返回 200；Python PUT 在客户端中断时会把半截文件 `os.replace` 成目标并返回 200。
3. **量化基线**：600MB/1200 文件清单，Swift 每次 0.27–0.30s 全量 SHA-256；Python 冷缓存 0.29s、热缓存 0.028–0.030s（约 10×）。256MB 单文件：PUT 峰值 RSS 871MB / 4.88s，GET 峰值 RSS 795MB（基线 8.3MB）。
4. **任务顺序**：T3 忽略与路径准入 → T1 清单哈希缓存 → T2 流式收发 → T4 NFC 归一化 → T5 Python 对齐 → T6 `touchDevice` 节流（可选）。T1/T2/T3/T4/T6 都改 `macapp/server.swift`，必须串行；契约见 §6。
5. **AC 固定 33 条**（AC-1…AC-33），测试矩阵见 §8。Android 编译在本机必须用 JDK 21：JDK 27 + Gradle 8.9 实测 `Unsupported class file major version 71`。

---

## 1. 能力盘点（从代码实际面枚举）

### 1.1 Mac Swift（`macapp/server.swift`、`macapp/app.swift`）

| 能力 | 位置 | 代码实际行为 |
|---|---|---|
| 请求接收 | `server.swift:82-105` | `conn.receive` 反复回调，`var buf = buffer` 后 `buf.append(data)`，每次回调复制已累积的整个 buffer；头部未解析前 1MB 上限，**解析后 body 无上限**；必须凑满 `Content-Length` 才进 `route`。 |
| Content-Length 解析 | `server.swift:107-115` | 找不到或解析失败返回 `0`。缺头时 `buf.count - bodyStart >= 0` 立即成立 → 以空 body 路由。 |
| 路由与鉴权 | `server.swift:129-...` | `/pair`、`/api/pair`、`/install`、`/netsync.apk` 免鉴权；其余要求 `X-Sync-Token`；暂停设备 423；每个鉴权请求调用 `touchDevice`。 |
| 设备活跃 | `server.swift:524-538` | 每次鉴权请求 `loadState() ?? state` → 合并 peers → `saveState(s)`，即每请求读+整写 `config.json`。 |
| 清单 | `server.swift:454-492` | 栈式遍历；过滤后对**每个文件**调用 `sha256(url)`，1MB 分块；目录读失败 `lastError` 置错并返回 `[]`，路由层回 500。 |
| 清单过滤 | `server.swift:23-40` | `skipDirs`（`.git`/`.obsidian`/`.smart-env`/`.netsync`/`.cursor`/`.claude`/`.agents`/`.copilot`/`copilot`/`node_modules`/`__pycache__`/`.venv`/`videos`）；`ignoreSuffixes` 用 `name.contains`（`.part`/`.netsync-tmp`/`.conflict-`/`.sync-conflict-`）；`ignoreNames`；扩展名 `db*`/`sqlite*`。 |
| `/api/diag` | `server.swift:430-452` | 复制了同一套过滤规则（`walkOnly`），两处需同步改。 |
| 下载 | `server.swift:220-230` + `515-523` | `FileManager.contents(atPath:)` 整文件进内存，然后 `sendRaw` 把 header 和 body 再拼成一份 `Data`，峰值约 3× 文件大小。 |
| 上传 | `server.swift:233-259` | 整个 body 已在内存，`body.write(to:options:.atomic)` 落盘（atomic 会写临时文件再 rename）；`X-Mtime` 用 `setAttributes` 回写；不校验长度、不校验忽略、无大小上限。 |
| 删除 | `server.swift:261-270` | `try? removeItem`，无论是否存在都 200。 |
| 路径准入 | `server.swift:411-418` | `target.path.hasPrefix(base.path)`。**前缀判断错误**：文件夹 `/a/b`，`p=../bc/x` 得到 `/a/bc/x`，`hasPrefix("/a/b")` 为真，实测写出到文件夹外。 |
| 配置读写 | `app.swift:101-114` | `stateDir = ~/Library/Application Support/NetSync`；`loadState` 读 `config.json`；`saveState` 直接 `data.write(to:)`，非原子。GUI 与服务同进程，但 `mac_server.py` 是另一个进程也会写同一文件。 |

### 1.2 Python CLI（`mac_server.py`）

| 能力 | 位置 | 代码实际行为 |
|---|---|---|
| 忽略规则 | `30-48`、`132-160` | `DEFAULT_IGNORE` glob 列表 + 每文件夹 `.netsyncignore` 追加；`ignored()` 含 `/` 的匹配整条路径，纯名字匹配任意层。规则集与 Swift 不同（见 §1.4）。 |
| 哈希缓存 | `163-201` | `_HASHES` 全局字典；`file_hash` 只比较 `[st_size, int(st_mtime*1000)]`；键 `folderId:rel`。**PUT/DELETE 不失效**。 |
| 缓存落盘 | `176-182`、`236` | 每次 manifest 结束 `HASH_FILE.write_text(...)`，整文件非原子写。 |
| 清单 | `203-237` | `os.walk` + `file_hash`；`p` 为文件系统里的原始名字。 |
| 下载 | `do_GET` | 1MB 分块流式发送（这部分已经是对的）。 |
| 上传 | `358-391` | 按 `Content-Length` 循环读，读到 EOF 就 `break`，**不检查 `remaining` 是否归零**，随后无条件 `os.replace(tmp, target)`；缺头按 0 处理。 |
| 删除 | `393-410` | 直接 `unlink`，不做忽略检查。 |
| 并发 | `412` | `socketserver.ThreadingMixIn`，多个 handler 线程共享 `_HASHES`，无锁。 |
| 路径准入 | `240-247` | `resolve()` + `is_relative_to` 语义正确（`target != root and root not in target.parents`）。 |

### 1.3 Android（`android/app/src/main/java/com/lvhao/netsync/`）

| 能力 | 位置 | 代码实际行为 |
|---|---|---|
| 本地扫描 | `SyncEngine.java:70-90` | `collect()` 只跳过 `.netsync-*` 前缀、`.part`、`.netsync-tmp` 后缀；`.git`、`node_modules`、`*.db`、`.obsidian`、`videos` 全部纳入。 |
| 快速路径 | `SyncEngine.java:126-135` | size/mtime 在 2s 内且 `r.hash == b.hash` 直接复用基线。 |
| 删除传播 | `SyncEngine.java:187`、`199` | 远程有、本地无、基线有 → `client.delete`（手机删了）；本地有、远程无、基线有 → `l.delete()`（电脑删了）。**后者是忽略规则不一致时的数据丢失点。** |
| 基线 | `SyncState.java:43-76` | v3 制表符文本，`Files.write` 非原子；解析失败返回空 map（所有文件会被当成首轮）。 |
| 传输 | `SyncClient.java:137-188` | 上传定长流式；下载写 `.part` 再删旧文件 + rename。 |
| 轮询 | `MainActivity.java:53-60` | 前台每 60s 一次。 |

### 1.4 交接描述与代码不符 / 需补全的地方

1. **“Python 版已有同逻辑可对齐”**：结构对齐可以，行为不能照抄。Python 缓存只认 size+mtime，PUT 之后不失效；实测同尺寸同 mtime 改写内容，manifest 仍返回旧哈希（见 §2.1 证据）。Swift 缓存必须加入 ctime 一类“内容代际”信号，或在 PUT/DELETE 后持久失效。
2. **“`receive()` 等 Content-Length 满足才路由”**：只对“有 Content-Length 但没发完”成立。**没有该头时按 0 处理**，直接以空 body 走 PUT，目标被截成 0 字节且返回 200（实测 13B → 0B）。
3. **“下载 `contents(atPath:)` 整文件进内存”**：正确，但还漏了 `sendRaw` 的二次拼接；256MB GET 峰值 795MB，不是 256MB。
4. **“Android `collect()` 不跳过”**：正确；但迁移风险没提——升级前已经进入基线的 `.git/...` 条目，升级后本地扫描不再包含、远程清单也不包含，会走 `DELETE-REMOTE` 分支。必须在 Android 侧同时**丢弃基线里的忽略路径**，否则 `client.delete` 会被新服务端 403，整轮一直 `failed`。
5. **“NFC 归一化（macOS NFD vs Android NFC）”**：方向不准确。APFS 按创建时的字节存；Foundation 的 `URL(fileURLWithPath:relativeTo:)` 会把路径转成 **NFD**，所以 Swift 的 PUT 落盘是 NFD，而 Python 创建/上传的文件可能是 NFC。实测见 §2.4。
6. **“Mac manifest 跳过 `.git`/`node_modules`/`*.db` 等”**：不止这些。Swift 还跳过 `.obsidian` 整个目录、`videos`、`.cursor`、`.claude`、`.agents`、`.venv` 等；Python 只跳过 `.obsidian/plugins` 等子集。三端要统一的是一张**完整表**，不能只对齐三个例子。
7. **Swift 路径前缀判断有误**：`safeURL` 的 `hasPrefix(base.path)` 允许 `../<同前缀兄弟目录>/x` 写出文件夹外（实测 200 + 文件落在外面）。属于同一层“路径准入”，并入 T3。

### 1.5 已复现的基线事实（本机 macOS 27.2.1 / APFS）

| 事实 | 复现方式 | 结果 |
|---|---|---|
| 清单无缓存 | 600MB / 1200×512KB，curl `/api/manifest` 两次 | 0.302s、0.272s，JSON 147,625B |
| Python 缓存收益 | 同一目录，Python 服务 | 冷 0.290s → 热 0.0299s / 0.0283s，`hashes.json` 138KB |
| PUT 内存/耗时 | 256MB，采样 `ps -o rss` | 峰值 871,248KB，4.88s（基线 8,320KB） |
| GET 内存 | 256MB 已存在文件 | 峰值 795,344KB，0.126s |
| 缺 Content-Length | `curl -H 'Transfer-Encoding: chunked' --data-binary` | 200 `{"ok":true}`，目标 13B → 0B |
| Python 半截 PUT | 原始 socket 声明 1,000,000，只发 1,000 后关闭 | 目标文件 1000B，`.netsync-tmp` 不残留，即“半截文件被接受” |
| Python 旧哈希 | PUT 同尺寸 4B、同 `X-Mtime` | 磁盘 `4a8d8134f29b`，manifest 仍返回 `63c1dd951ffe` |
| `.git` 数据丢失链 | 虚拟手机 + 真实 Swift 服务两轮 | 第 1 轮上传 `.git/config`、`node_modules/x/index.js`；第 2 轮两者被本地删除；Mac 上 `.git/config` 仍在 |
| NFC 删除链 | 虚拟手机（字节精确文件系统）+ 真实 Swift 服务三轮 | 第 1 轮上传 NFC `café.txt`；第 2 轮下载 NFD `cafe\u0301.txt` 并删除 NFC 原件；第 3 轮稳定为 NFD |
| Swift 路径逃逸 | `p=../base2/escaped.txt` | 200，文件写到 `base2/` |
| Android 构建 | Gradle 8.9 + AGP 8.5.2 | JDK 27：`Unsupported class file major version 71`；JDK 21：`BUILD SUCCESSFUL in 9s`，APK 3.9MB |

> 说明：NFC 链的“手机文件系统”用字节精确的虚拟 map 模拟（APFS 本身对 Unicode 不敏感，直接在本机建两个文件无法复现 ext4/F2FS 的行为）；服务端是真实的 Swift 代码。

---

## 2. 方案

### 2.1 T3（先做）：忽略规则三端一致 + 服务端路径准入

**改动**
- 新增 `macapp/syncpath.swift`：
  - `enum SyncPath { static func key(_ rel: String) -> String }`（T1 用；T3 先建文件时可只放 `isIgnored`）
  - `static func isIgnored(_ rel: String) -> Bool`，按 §2.1 的表逐 component 判定。
- `server.swift`：`manifest`、`walkOnly`、PUT、DELETE 统一调用 `isIgnored`；PUT/DELETE 命中返回 403 `{"error":"ignored path"}`，且在创建目录/临时文件之前拒绝。
- `safeURL` 改为 `target.path == base.path || target.path.hasPrefix(base.path + "/")`；拒绝空 `p`、绝对路径、解析后越界；统一 400。
- `mac_server.py`：`do_PUT`/`do_DELETE` 在 `safe_target` 后加 `ignored(rel, patterns_for(folder))` → 403。
- `SyncEngine.java`：
  - `collect()` 应用同一张表（按 component 匹配，大小写敏感）。
  - `scanLocal()` 保持 `Map<String, File>`（T4 需要真实 File 对象，不能只存路径字符串）。
  - 载入 `base` 后、进入 reconcile 前，过滤掉 `isIgnored(rel)` 的键；被过滤的条目不进 `after`，随本轮 `SyncState.save` 自然消失。
  - 对 `r == null && l == null && b != null` 且被忽略的 rel：直接 `continue`，绝不调用 `client.delete`。
- 测试脚手架（同任务）：`tests/SwiftHarness/main.swift` + `app.swift` 增加 `NETSYNC_STATE_DIR` 覆盖（3 行）。原因：`NSHomeDirectory()` 不认 `HOME`（实测），没有覆盖会写用户真实 `config.json`。

**统一忽略表（三端唯一权威）**
```
DIR_NAMES   = .git .obsidian .smart-env .netsync .cursor .claude .agents
              .copilot copilot node_modules __pycache__ .venv videos
EXACT_NAMES = .DS_Store .AppleDouble .LSOverride .netsync-state .netsync-sent
PREFIXES    = "._"
SUFFIXES    = .part .netsync-tmp .swp .swo "~"
INFIXES     = .conflict- .sync-conflict-
EXTENSIONS  = db db-wal db-shm sqlite sqlite-wal sqlite-shm
```
- 目录名匹配**任意一层 component**；其余匹配 basename。
- 大小写敏感（与 Swift 现状、Android ext4 一致；macOS 默认大小写不敏感，但目录项返回的是存储名）。
- `.netsyncignore` 仍只由 Python 读取（见裁决 A-6），不进入三端契约。
- 由 `contains` 改 `endsWith` 的只有 `.part`/`.netsync-tmp`；`.conflict-`/`.sync-conflict-` 继续用 infix（文件名是 `<name>.conflict-<mtime>`）。

**风险与可复现事实**
- 旧 APK（无忽略）仍会 PUT `.git/config`：新服务端 403，`SyncClient` 非 200 抛 IOException → `failed++`，不会进入远程清单，不会删除任何本地文件。升级顺序不敏感。
- 新 APK + 旧服务端：新 APK 不上传忽略路径，但旧服务端清单可能仍包含历史 `.git` 条目；新 APK 的 base 里没有它，按 `r != null && l == null && b == null` 会下载它。这是“反向”垃圾同步，不丢数据。建议先升 Mac 服务端。
- 基线裁剪只在内存与 `SyncState.save` 时生效；不主动删任何用户文件。

### 2.2 T1：Swift 清单哈希缓存

**设计**
- 新增 `macapp/hashcache.swift`（`final class HashCache`，串行队列内使用，无需锁——服务本身是串行队列）。
- 缓存文件 `~/Library/Application Support/NetSync/hashes.json`，v2 格式：
  ```json
  {"v":2,"entries":{"<folderId>:<rel>":[size,mtimeMs,ctimeMs,sha256]}}
  ```
  `rel` 用 `SyncPath.key`（NFC），与 T4 兼容。
- 命中条件：`size == st_size && mtimeMs == st_mtime*1000 && ctimeMs == st_ctime*1000`。`ctime` 由 `lstat` 取（`URLResourceValues` 不暴露），每次清单多一次 `stat`，相对 SHA-256 可忽略。
- **为什么加 ctime**：Python 实测证明“同尺寸 + 同 mtime 改写”会让 size+mtime 缓存永久返回旧哈希；PUT 回写 `X-Mtime` 正是这个形状。ctime 在 `write/utime/rename` 时必变，关掉这个洞，且不要求每次 PUT 同步落盘。
- PUT 成功后：把**本次写入字节的 SHA-256**（T2 的增量哈希；T1 阶段可 `sha256(url)`）与新的 size/mtime/ctime 写入内存缓存；DELETE 成功后删除对应键。两者都置 dirty。
- 落盘：`saveIfDirty()`，距上次落盘 ≥1s 才写；`Data.write(options:.atomic)`；解析失败/旧格式（无 `"v":2`）→ 空缓存重算，不报错。
- `manifest()`：`h` 从缓存取；`stat` 失败不缓存、保持现状返回 `""`。
- `build-mac.sh`：编译列表加入 `macapp/syncpath.swift`、`macapp/hashcache.swift`。

**被否决的备选**
- 只按 size+mtime：实测会永久陈旧（见上），否决。
- 每个 PUT/DELETE 立即整文件落盘：100 个文件上传 = 100 次全量 JSON 写；ctime 已保证正确性，debounce 足够，否决。
- 分文件夹缓存文件：多文件、目录删除后要清理，收益为零，否决。
- FSEvents 主动失效：睡眠/重启期间事件会丢，复杂度高，否决。

**风险**
- `hashes.json` 与 Python 共用：旧 Python 会把 v2 顶层当普通 dict（不崩，但会写脏）；新 Python 由 T5 对齐。Swift 加载器只认 v2，其余一律丢弃。
- 10 万文件时 JSON ~11MB，1s 一次的写入是可接受的；若实测超 50ms，改为按 folder 分片（后续优化，不进本任务）。

### 2.3 T2：流式 PUT/GET

**设计**
- `receive` 改成两阶段状态机：
  1. 头部阶段：只累积到 `\r\n\r\n`，上限 1MiB；解析 `Content-Length`。
     - PUT 且缺 `Content-Length` → 411，`conn.cancel()`。
     - `Content-Length > maxBodyBytes` → 413，`conn.cancel()`。
  2. body 阶段：`safeURL` + `isIgnored` 通过后，在目标同目录打开 `<basename>.<uuid>.netsync-tmp`（`O_WRONLY|O_CREAT|O_TRUNC`, 0600），每个回调 `FileHandle.write`，同时 `SHA256.update`；累计 `received`。
     - `received == length`：`close` → 设 `X-Mtime` → `rename(2)` 原子替换 → 更新哈希缓存 → 200。
     - EOF/连接错误/`received < length`：`close` + `unlink(tmp)` → 不碰目标；能回包则 400。
- **绝不**在未收满时 rename；这条是数据完整性红线（Python 现状违反）。
- GET：`sendHead`（只发 header，不拼 body）+ `FileHandle` 1MiB 循环 `conn.send(content:isComplete:)`；最后一块 `isComplete: true`。大小取 `attributesOfItem`，发送字节数与 `Content-Length` 一致。
- 临时文件命名 `<basename>.<uuid>.netsync-tmp`：每次 PUT 唯一，同路径并发不会互相截断/删除；完成后各自 `rename(2)`，最终以最后完成的一次为准（last rename wins），两次都回 200。Python 是线程模型，T5 对齐同一命名与并发语义。
- 上限：`maxBodyBytes = 8GiB`，可用环境变量 `NETSYNC_MAX_BODY_BYTES` 覆盖（仅测试用；默认值写死）。
- 失败清理：任何 early return 都走 `defer { try? FileHandle.close(); if !committed { unlink(tmp) } }`。

**被否决的备选**
- 先收完再写（现状）：256MB 峰值 871MB，4.88s，且每次回调复制整个 buffer，否决。
- 临时文件放系统临时目录：跨卷 rename 不是原子操作，否决。
- `mmap` 整个文件再发送：虚拟内存不省 RSS，文件被截断会 SIGBUS，否决。
- 支持 Range/断点续传：手机端没有该协议，扩大范围，否决（记为后续）。

**风险**
- 磁盘满：`write` 抛错 → 删临时文件 → 500，目标保持旧版本。
- 连接在 rename 前断开：临时文件残留，但被忽略表覆盖；唯一名不会被下次同路径 PUT 复用/truncate，也就不会串到新上传。残留上限 = 失败次数 × 文件大小，可接受；不做自动清扫（避免误删用户文件）。
- 8GiB 上限对手机视频足够；超限返回 413，客户端按失败重试，不破坏旧文件。

### 2.4 T4：NFC 归一化

**事实**：`URL(fileURLWithPath: "café.txt", relativeTo: base).path` 已是 `cafe\u0301.txt`；Swift PUT 落盘 NFD，manifest 原样返回 NFD。Android 的 `File.getName()` 是 NFC（用户在手机上创建的文件），键不匹配 → 下载新文件 + 删除旧文件（实测三轮）。

**设计**
- `SyncPath.key(rel)` = `rel.precomposedStringWithCanonicalMapping`（NFC，逐段即可，整串等价）。
- Swift `manifest` 的 `"p"` 用 `SyncPath.key(rel)`；缓存键同（T1 已用）。
- Python `manifest` 的 `"p"` 与 `file_hash` 键用 `unicodedata.normalize("NFC", rel)`；`safe_target` 仍用原始 rel 访问文件（APFS 不敏感），不做磁盘改名。
- Android：
  - `collect()` 的键 = `Normalizer.normalize(name, NFC)`，value 保留真实 `File`。
  - `SyncState.load()` 读出的键统一 NFC；与本地 map 比较前归一化。
  - 下载到“已存在但名字是 NFD”的路径时用 map 里的 `File`（不要 `new File(root, key)` 重建）；下载新文件才用 NFC 键创建。
  - 同一目录里 NFC/NFD 两个名字在 ext4 可以共存，归一化后会撞键：按原始文件名字典序取第一个参与同步，其余跳过并在 `Progress` 里计一条 warning；**不删除任何一个**。
- 不做磁盘 rename：避免用户可见改名、丢 xattr/权限，也避免 Finder 里“文件突然变名字”。

**被否决的备选**
- 全部用 NFD：Android 的 `Normalizer`、JSON 工具、用户输入默认 NFC，转换点更多，否决。
- 只改 manifest 输出、不改 Android 键：会把现有 NFD 文件当成“远程新增”，触发一次性删除/重下，否决。
- 服务端落盘时强制改名 NFC：用户可见改名 + 可能破坏硬链接，否决。

**风险**
- 升级首轮：如果只升 Mac 不升 Android，旧 APK 仍会按 NFC/NFD 差异重下一次；升级后稳定。Android 的键归一化保证首轮零传输（AC-23）。
- 冲突副本名 `<name>.conflict-<mtime>` 里的 `name` 用 NFC，避免产生新的 NFD 垃圾。

### 2.5 T5：Python 服务对齐（缓存 / 忽略 / 半截 PUT / 并发）

- `file_hash` 的 stamp 加 `st_ctime_ns`（或 `int(st_ctime*1000)`），v2 格式与 Swift 一致；旧 flat/3 元组文件一律丢弃重算。
- PUT：校验 `remaining == 0` 才 `os.replace`；否则 `unlink(tmp)` + 400。缺 `Content-Length` → 411。
- DELETE：忽略路径 → 403。
- manifest：`"p"` NFC；缓存键 NFC。
- `_HASHES` 加 `threading.Lock`；`save_hashes` 写临时文件 + `os.replace` 原子替换；debounce 与 Swift 同为 1s。
- `ignored()` 换成本文 §2.1 的同一张表（保留 `.netsyncignore` 追加语义）。

**被否决的备选**：只做 Swift、Python 维持现状——Python 是 README 里公开的 CLI 服务入口，同样的数据丢失/陈旧哈希问题会复现，否决。

### 2.6 T6（可选，最后）：`touchDevice` 节流 + 配置原子写

- `touchDevice` 仍每请求 `loadState()`（保证 GUI 改的 folders 不被覆盖），但 `saveState` 最多 10s 一次；保存前重新 `loadState`，只把 peers 合并进最新 state 再写。
- `app.swift:109-114` 的 `saveState` 改临时文件 + `rename` 原子替换。
- 不做：把 peers 改成不落盘（重启后在线状态全丢，否决）。

---

## 3. 歧义裁决表

| # | 歧义点 | 选项 A | 选项 B | 选 | 为什么 | 被否选项的后果 |
|---|---|---|---|---|---|---|
| A-1 | 缓存有效期信号 | size+mtime | size+mtime+ctime | **B** | 实测 size+mtime 在同尺寸同 mtime PUT 后永久陈旧 | A：manifest 永远返回旧哈希，手机反复上传/冲突 |
| A-2 | 缓存失效时机 | 仅 PUT/DELETE 内存失效 | 失效 + 立即整文件落盘 | **仅内存失效 + 1s debounce** | ctime 已保证崩溃后不会误命中；避免批量上传时 N 次全量写 | 立即落盘：100 文件上传 = 100 次 138KB+ 写，慢且无收益 |
| A-3 | 忽略规则的执行点 | 只过滤 manifest | manifest + PUT/DELETE | **B** | 旧客户端仍会上传 `.git`，只过滤清单会留下“服务器有、清单没有”的幽灵文件 | A：旧 APK 可继续写入忽略路径，且下一轮被客户端当删除 |
| A-4 | GET 是否拒绝忽略路径 | 拒绝 | 允许读 | **允许** | GET 不改变两端状态；用户可能想读一个后来被规则覆盖的文件 | 拒绝：无收益，新增 404 兼容问题 |
| A-5 | 忽略匹配方式 | `contains`（Swift 现状） | `endsWith`（.part/.netsync-tmp）+ infix（.conflict-） | **B** | `report.part.notes` 这类用户文件不该被吞；冲突副本必须靠 infix | A：误伤合法文件；且三端难以用同一规则表达 |
| A-6 | `.netsyncignore` 是否进三端 | 三端都实现 | 仅 Python | **仅 Python** | Swift/Android 没有解析器，新增语法是三倍工作量；本次目标是内置表一致 | 三端实现：超出“忽略规则一致”的范围，且大小写/glob 语义容易再次分叉 |
| A-7 | 大小写 | 敏感 | 不敏感 | **敏感** | 与 Swift 现状、Android ext4 一致；macOS 目录项返回存储名 | 不敏感：`.GIT` 在 Android 上会被误忽略，且三端 Unicode/大小写折叠规则难统一 |
| A-8 | 时区/时间精度 | 2s 容差（现状） | 精确 ms | **保持 2s** | macOS/Android mtime 精度不同，现状已工作 | 精确比较：每轮都判“变了”，全量重传 |
| A-9 | PUT 缺 Content-Length | 当作 0（现状） | 411 | **B** | 实测会把目标截成 0B 并 200，静默数据丢失 | A：任何不带 CL 的客户端都能清空文件 |
| A-10 | 半截 PUT | rename 部分文件（Python 现状） | 删除临时文件 + 4xx | **B** | 半截文件带成功 mtime，会被当成已同步 | A：手机/网络抖动后文件内容静默损坏 |
| A-11 | body 上限 | 无上限 | 8GiB | **8GiB** | 覆盖手机视频；防止单个请求打满磁盘 | 无上限：恶意/异常客户端可写满磁盘；上限过小：大视频失败 |
| A-12 | 临时文件位置/命名 | 系统临时目录 + uuid | 目标目录 `<name>.<uuid>.netsync-tmp` | **B** | 同卷 rename 才原子；唯一名避免同路径并发互删/互写；忽略表按 `.netsync-tmp` 后缀覆盖 | A：跨卷 rename 非原子，失败会留半文件 |
| A-13 | NFC 方向 | NFC | NFD | **NFC** | Android/JSON/用户输入默认 NFC；Swift 访问文件仍可用 NFD，APFS 不敏感 | NFD：Android 需要额外转换，下载新文件仍会是 NFC，永远对不上 |
| A-14 | Android 归一化后撞键 | 后写覆盖 | 保留第一个、跳过其余并告警 | **B** | 任何自动“解决”都会删用户文件；跳过是唯一不丢数据的选项 | A：静默覆盖其中一个文件 |
| A-15 | 服务端清单读目录失败 | 返回空清单 | 500 | **500（现状）** | 空清单会让客户端按“远程删除”传播，必须让整轮失败 | 空清单：一次权限错误会删光手机对应目录 |
| A-16 | 删除不存在的文件 | 404 | 200 幂等 | **200（现状）** | 客户端删除是幂等重试语义 | 404：客户端把已删文件计为失败，反复重试 |
| A-17 | 403 还是 404 表示忽略 | 404 | 403 | **403** | 明确告诉客户端“策略拒绝”，便于日志/测试区分 | 404：与“真不存在”混淆，无法定位配置问题 |
| A-18 | 清单路径分隔符/空 rel | 允许空 | 拒绝空、绝对路径、`..` 越界 | **拒绝** | `safeURL` 前缀 bug 已证明可逃逸；空 rel 指向目录本身 | 允许：PUT 可写目录路径/越界，行为未定义 |
| A-19 | `videos` 目录 | 继续忽略 | 纳入同步 | **继续忽略（现状）** | 本次不改产品语义；README 已写明 | 纳入：大文件传输把 60s 轮询拖垮，需要另设计 |
| A-20 | Python `.obsidian` 子集 | 维持只忽略 plugins/cache | 整目录忽略（与 Swift 一致） | **整目录** | 三端一致优先；Swift 已整目录忽略多年 | 维持：Obsidian 配置在 Python 下同步、在 App 下不同步，正是本次要消除的分叉 |
| A-21 | 缓存文件共享 | Swift 单独文件 | 共用 `hashes.json` v2 | **共用 v2** | 两个服务不会同时跑，但用户可能切换；v2 + 宽容加载可共存 | 单独文件：切换服务后全量重算，且两套缓存长期漂移 |
| A-22 | 测试用状态目录 | 写真实 `~/Library/...` | `NETSYNC_STATE_DIR` 覆盖 | **B** | `NSHomeDirectory()` 不认 `HOME`（实测），否则测试会污染真实配置 | A：测试写坏用户 `config.json` |

---

## 4. 默认值决策

| 参数 | 值 | 为什么 | 上限/超限行为 |
|---|---|---|---|
| `maxBodyBytes` | 8 GiB | 覆盖手机 4K 视频；手机存储常见 256GB，单文件 8GiB 足够 | 超过 → 413，临时文件删除，目标不动；`NETSYNC_MAX_BODY_BYTES` 可覆盖（仅测试） |
| 头部缓冲 | 1 MiB | 现有值，足够所有头 | 超过 → 400/cancel |
| GET/PUT 分块 | 1 MiB | 与 Python 一致；单块内存可控 | — |
| 缓存落盘间隔 | 1s | 批量上传时合并写；138KB/1200 文件，10 万文件 ~11MB 仍可接受 | 进程被杀最多丢 1s 的缓存更新；ctime 保证不会误命中 |
| `touchDevice` 落盘间隔 | 10s | peers 在线窗口 90s，GUI 1.5s 刷新；10s 延迟不可见 | 崩溃最多丢 10s 在线状态，不影响文件 |
| mtime 容差 | 2000ms | 现状；macOS/Android 精度差异 | 不改 |
| 在线窗口 | 90s / 保留 150s | 现状 | 不改 |
| 轮询 | 60s | 现状 | 不改（自适应轮询另立项） |
| 临时文件后缀 | `.netsync-tmp` | Python/Android 现有清理规则已识别 | 残留被忽略，不参与清单 |
| 忽略返回码 | 403 | 区分策略拒绝与不存在 | — |

---

## 5. 任务拆分

> 合并顺序即下表顺序。每个任务单独 PR（分支 `feat/perf-tN-*`，基于上一任务合并后的 main）；如果 Orca 固定在同一工作区串行提交，则等价为 6 个独立 commit、最后一个 PR，**不把两个任务混进一个 commit**。

| # | 任务 | 主要文件 | 估算 | AC | 依赖 | PR |
|---|---|---|---|---|---|---|
| T3 | 忽略表三端一致 + 服务端路径准入 + 测试脚手架 | `macapp/syncpath.swift`(新)、`macapp/server.swift`、`macapp/app.swift`(state dir)、`mac_server.py`(PUT/DELETE)、`SyncEngine.java`、`tests/SwiftHarness/main.swift`(新) | ~320 | AC-1…AC-6 | 无 | 是 |
| T1 | Swift 清单哈希缓存（v2 + ctime + 原子落盘） | `macapp/hashcache.swift`(新)、`macapp/server.swift`、`macapp/syncpath.swift`、`build-mac.sh` | ~180 | AC-7…AC-13 | T3 | 是 |
| T2 | 流式 PUT/GET + 长度校验 + 8GiB 上限 | `macapp/server.swift` | ~260 | AC-14…AC-21 | T1（PUT 用增量哈希写缓存） | 是 |
| T4 | NFC 键归一化（Swift 输出 / Python / Android） | `macapp/server.swift`、`macapp/syncpath.swift`、`mac_server.py`、`SyncEngine.java`、`SyncState.java` | ~200 | AC-22…AC-26 | T3、T1 | 是 |
| T5 | Python 对齐：ctime 缓存、半截 PUT、忽略、锁、NFC | `mac_server.py` | ~180 | AC-27…AC-30 | T1、T3、T4 | 是 |
| T6 | `touchDevice` 节流 + 配置原子写（可选） | `macapp/server.swift`、`macapp/app.swift` | ~60 | AC-31…AC-33 | 无（最后合并） | 是 |

**为什么 T3 第一**：它是唯一会删用户文件的缺陷，收益无法用毫秒衡量；且 T1/T4 的 `syncpath.swift` 由它创建，先落地可减少后续文件冲突。

**为什么 T1 在 T2 前**：T2 的 PUT 增量哈希直接写 T1 的缓存接口；反过来 T2 要先落盘再算哈希，多一次全文件读。

**共享文件归属**
- `macapp/server.swift`：T3→T1→T2→T4→T6 严格串行，后一个任务基于前一个已合并的 main。
- `macapp/syncpath.swift`：T3 创建（`isIgnored`），T1 加 `key`，T4 实现 `key` 的 NFC 版本。
- `macapp/hashcache.swift`：T1 独占。
- `mac_server.py`：T3（忽略）→ T4（NFC）→ T5（缓存/半截/锁）串行。
- `SyncEngine.java` / `SyncState.java`：T3 改扫描与基线裁剪，T4 改键归一化；串行。

---

## 6. 跨任务契约（确定后即为契约，变更需修订本文）

1. **路径键**：`SyncPath.key(rel) = NFC(rel)`；三端同名函数/方法：
   - Swift：`String.precomposedStringWithCanonicalMapping`
   - Python：`unicodedata.normalize("NFC", rel)`
   - Java：`Normalizer.normalize(rel, Normalizer.Form.NFC)`
2. **忽略判定**：`isIgnored(rel)` 语义与 §2.1 的表完全一致；`rel` 以 `/` 分隔、无前导 `/`、无 `.`/`..`；先归一化再判定。
3. **哈希缓存 v2**：`{"v":2,"entries":{"<folderId>:<key>":[size,mtimeMs,ctimeMs,sha]}}`；加载只认 v2；写入必须 `atomic`（Swift `Data.write(.atomic)`，Python 临时文件 + `os.replace`）；同一进程同一时刻只允许一个写者（Swift 串行队列 / Python `Lock`）。
4. **临时文件**：`<target basename>.<uuid>.netsync-tmp`，与目标同目录，0600；每次 PUT 唯一；成功才 rename；失败只删自己的临时文件；清单/上传/删除都忽略 `.netsync-tmp` 后缀。同一路径并发 PUT 各自独立写临时文件，互不取消，最终以最后完成的一次 rename 为准。
5. **PUT 语义**：必须带 `Content-Length`（否则 411）；必须收满才 rename（否则 400 + 删临时文件）；成功 200 `{"ok":true}`；`X-Mtime` 单位 ms，可缺省（缺省则保留写入时间）。
6. **DELETE 语义**：忽略路径 403；其余无论是否存在都 200 `{"ok":true}`。
7. **GET 语义**：忽略路径允许；不存在 404；200 必须带准确的 `Content-Length`，`Content-Type: application/octet-stream`。
8. **错误码**：400 路径非法/参数缺失；401 token 错；403 忽略路径；404 不存在；411 缺 CL；413 超上限；423 暂停；500 内部错误（含目录读失败）。
9. **清单**：`p/s/m/h` 字段名不变；`p` 为 NFC；`h` 为 64 位小写 hex；目录读失败 → 500，绝不返回空清单冒充成功。
10. **测试入口**：`NETSYNC_STATE_DIR` 覆盖状态目录；`NETSYNC_MAX_BODY_BYTES` 覆盖 body 上限；`tests/SwiftHarness/main.swift` 编译命令：
    ```
    swiftc -O macapp/app.swift macapp/server.swift macapp/syncpath.swift macapp/hashcache.swift \
      tests/SwiftHarness/main.swift -o /tmp/netsync-harness
    NETSYNC_STATE_DIR=$(mktemp -d) NETSYNC_TEST_FOLDER=... NETSYNC_TEST_PORT=... \
      NETSYNC_TEST_TOKEN=... /tmp/netsync-harness
    ```

---

## 7. 验收标准（AC-1…AC-33）

> 每条都可被测试独立判定；全流程用这套编号，不重排。

### T3（AC-1…AC-6）

- **AC-1** 手机目录含 `.git/config`、`node_modules/pkg/index.js`、`notes.db`、`.obsidian/app.json`、`videos/a.mp4` 和普通文件；一轮同步后，服务端清单只出现普通文件，忽略路径一个都没有上传。
- **AC-2** 对上述任一忽略路径发 PUT 或 DELETE，返回 403；目标文件内容/存在性不变；响应体不是 `{"ok":true}`。
- **AC-3** 用旧版本产生的 `.netsync-state`（含 `.git/config`、`node_modules/...` 基线条目）启动新 APK：不发送任何 DELETE，手机本地 `.git/config` 仍在，本轮结束后基线里这些键消失。
- **AC-4** `my_node_modules.txt`、`notes.db.bak`、`a/b/node_modules/c.txt` 中前两个正常同步，第三个被忽略；`.GIT/config`（大写）不被忽略（大小写敏感）。
- **AC-5** PUT/DELETE `p=../<同前缀兄弟目录>/x`、`p=/etc/passwd`、空 `p` 均返回 400，文件夹外不产生/不删除任何文件。
- **AC-6** 模拟旧 APK 直接 PUT `.git/config`：403，Mac 上不出现该文件；随后 `/api/manifest` 仍不包含它。

### T1（AC-7…AC-13）

- **AC-7** 首轮 manifest 中每个文件的 `h` 与 `shasum -a 256` 一致（1200 文件抽样 50 + 边界文件全查）。
- **AC-8** 600MB/1200 文件：第二次 manifest 耗时 ≤ 第一次的 1/5（同机、同页缓存），两次返回的 JSON 逐字段相等。
- **AC-9** PUT 同尺寸、同 `X-Mtime` 的新内容：随后 manifest 的 `h` 等于新内容哈希（不得复用旧值）。
- **AC-10** DELETE 后重建同名、同尺寸、同 mtime 文件：manifest 返回新哈希。
- **AC-11** PUT 成功后 `kill -9` 服务，重启再取 manifest：`h` 仍正确（ctime 兜底）。
- **AC-12** 删除/写坏/写入旧格式 `hashes.json` 后启动：manifest 仍正确；文件被重写为 v2；目录里没有 `.tmp` 残留。
- **AC-13** 一个 manifest 请求进行中发起 PUT（串行队列下会排队）：两者都返回 200；manifest JSON 可解析；随后 manifest 的 `h` 为新值。

### T2（AC-14…AC-21）

- **AC-14** 256MB PUT：峰值 RSS < 64MB；落盘 SHA-256 与源一致；mtime 等于 `X-Mtime`。
- **AC-15** 256MB GET：峰值 RSS < 64MB；字节完全一致；`Content-Length` 正确。
- **AC-16** 无 `Content-Length` 的 PUT（chunked）：411；目标文件字节数与内容不变（不得截断）。
- **AC-17** 客户端发送 50% 后断开：目标文件不变；同目录无 `.netsync-tmp` 残留；下一轮 manifest 的 `h` 不变。
- **AC-18** `NETSYNC_MAX_BODY_BYTES=1048576` 时 PUT 2MB：413；无临时文件；目标不变。
- **AC-19** 同一路径连续两次 PUT：最终内容为第二次；无临时文件；两次都 200。
- **AC-20** `Content-Length: 0` 的 PUT：200，生成 0 字节文件；manifest 中 `s=0`。
- **AC-21** 回归：GET 不存在 → 404；错 token → 401；暂停设备 → 423；PUT→GET 往返字节一致；DELETE 不存在 → 200。

### T4（AC-22…AC-26）

- **AC-22** 手机上传 NFC 名 `café.txt`：manifest 的 `p` 为 NFC；连续 3 轮零上传/零下载/零删除。
- **AC-23** 手机已有 NFD 名 `cafe\u0301.txt`，服务端 manifest 返回 NFC：本轮零传输、零删除，文件仍在（键映射到真实 File）。
- **AC-24** 旧 `.netsync-state` 里是 NFD 键：升级后首轮不删除、不重传，基线键变为 NFC。
- **AC-25** Mac 上放一个 NFD 名文件：Swift 与 Python 的 manifest 都返回 NFC `p`；`GET` 用 NFC `p` 能取到内容。
- **AC-26** 手机同一目录同时有 NFC 和 NFD 两个名字：只同步字典序第一个；另一个不被删除；`Progress` 有跳过提示。

### T5（AC-27…AC-30）

- **AC-27** Python：同尺寸同 mtime PUT 后 manifest 返回新哈希（ctime 生效）。
- **AC-28** Python：PUT/DELETE 忽略路径 → 403；声明 1,000,000 只发 1,000 后断开 → 400，目标不存在/不变，无 `.netsync-tmp`。
- **AC-29** Python：8 线程并发 4 个 manifest + 4 个 PUT：全部 2xx；`hashes.json` 是合法 v2 JSON；无 500。
- **AC-30** Python 回归：普通文件 PUT/GET/DELETE、`X-Mtime`、404/401 行为与改动前一致。

### T6（AC-31…AC-33）

- **AC-31** 5 秒内 50 个鉴权请求：`config.json` 写入次数 ≤ 2；这期间通过 GUI 新增的 folder 不丢失。
- **AC-32** `saveState` 期间 `kill -9`：`config.json` 仍可解析，token/folders 完整（原子写）。
- **AC-33** 暂停/恢复仍立即生效（423/200），peers 在线状态在 15s 内反映到 GUI。

---

## 8. 测试矩阵

> 五类路径：正常 / 边界 / 失败异常 / 并发时序 / 回归。Swift 服务端默认串行，所谓“并发”是连接交错与排队语义；Python 是线程模型，需真并发。

### T3

| 类别 | 场景 | 期望 | 验证方式 | AC |
|---|---|---|---|---|
| 正常 | 手机扫描含 `.git`/`node_modules`/`*.db` 的目录 | 只上传普通文件 | Harness + 虚拟手机脚本（见 §9）或真机 | AC-1 |
| 边界 | `my_node_modules.txt`、`notes.db.bak`、深层 `a/b/node_modules` | 前两个同步，第三个忽略 | Harness + 构造目录 | AC-4 |
| 失败异常 | 旧 APK PUT `.git/config` | 403，文件不落盘 | curl + `test -f` | AC-6 |
| 并发时序 | 旧基线裁剪与新扫描同时发生（同一轮内） | 不发 DELETE，基线键消失 | 预置 `.netsync-state` + 两轮 | AC-3 |
| 回归 | 普通文件上传/下载/删除 | 与改动前一致 | 全量 AC-21 子集 | AC-21 |

### T1

| 类别 | 场景 | 期望 | 验证方式 | AC |
|---|---|---|---|---|
| 正常 | 1200 文件首轮 vs 第二轮 | 哈希全对；第二轮 ≥5× 快 | `curl -w time_total` + `shasum` | AC-7、AC-8 |
| 边界 | 0 字节、1 字节、带空格/Unicode 名 | 哈希正确、缓存命中 | 构造边界文件 | AC-7 |
| 失败异常 | 损坏/旧格式缓存；PUT 后 kill -9 | 重算正确；重启后仍正确 | 手改 JSON；`kill -9` | AC-11、AC-12 |
| 并发时序 | manifest 与 PUT 排队 | 都 200，随后哈希为新值 | 并行 curl | AC-13 |
| 回归 | 清单字段/排序/过滤 | 与 T3 后一致 | 对比 JSON | AC-8 |

### T2

| 类别 | 场景 | 期望 | 验证方式 | AC |
|---|---|---|---|---|
| 正常 | 256MB PUT/GET | RSS < 64MB，字节一致 | `ps` 采样 + `shasum` | AC-14、AC-15 |
| 边界 | 0 字节、恰好 1 块、恰好上限 | 200/413 边界正确 | 构造文件 | AC-18、AC-20 |
| 失败异常 | 缺 CL、半截断开、磁盘只读 | 411/400/500；目标不变；临时文件清理 | curl/socket + 检查目录 | AC-16、AC-17 |
| 并发时序 | 两次 PUT 同路径；PUT 期间 GET | 最终为第二次；GET 不读到半文件 | 顺序/并行 curl | AC-19 |
| 回归 | 401/423/404、PUT→GET 往返 | 与改动前一致 | 契约脚本 | AC-21 |

### T4

| 类别 | 场景 | 期望 | 验证方式 | AC |
|---|---|---|---|---|
| 正常 | NFC 名上传 + 3 轮 | 零传输零删除 | 虚拟手机/真机 | AC-22 |
| 边界 | NFD 名本地文件；NFC+NFD 同名共存 | 零删除；只同步一个并告警 | 虚拟手机（字节精确） | AC-23、AC-26 |
| 失败异常 | 下载中断后重试 | 不产生半文件/不删除旧文件 | 断网/杀进程 | AC-17 复用 |
| 并发时序 | 归一化后键碰撞 + 同时下载 | 不覆盖另一个文件 | 构造碰撞目录 | AC-26 |
| 回归 | 旧 `.netsync-state` NFD 键 | 首轮零删除 | 预置状态文件 | AC-24 |

### T5

| 类别 | 场景 | 期望 | 验证方式 | AC |
|---|---|---|---|---|
| 正常 | 同尺寸同 mtime PUT | 新哈希 | Python 服务 + curl | AC-27 |
| 边界 | 0 字节 PUT、忽略路径大小写 | 200/403 正确 | curl | AC-28 |
| 失败异常 | 半截 PUT、磁盘错 | 400/500，无目标/临时文件 | 原始 socket | AC-28 |
| 并发时序 | 8 线程 manifest+PUT | 无 500，JSON 合法 | 线程脚本 | AC-29 |
| 回归 | 普通 PUT/GET/DELETE | 不变 | 契约脚本 | AC-30 |

### T6

| 类别 | 场景 | 期望 | 验证方式 | AC |
|---|---|---|---|---|
| 正常 | 50 请求/5s | 写入 ≤2 次 | `stat` mtime + 计数包装 | AC-31 |
| 边界 | 0 请求 / 恰好 10s | 不多写/按阈值写 | 计时 | AC-31 |
| 失败异常 | 保存中 kill -9 | JSON 可解析 | `kill -9` + `jq` | AC-32 |
| 并发时序 | 请求风暴中 GUI 加文件夹 | 不丢 folder | GUI/脚本改 config + 请求 | AC-31 |
| 回归 | 暂停/恢复、peers 展示 | 立即生效，15s 内可见 | 手工/截图 | AC-33 |

### 编译与运行基线

```sh
# Swift（构建后清理产物）
swiftc -O -o /tmp/netsync/NetSync macapp/main.swift macapp/app.swift \
  macapp/server.swift macapp/syncpath.swift macapp/hashcache.swift
# 或 bash build-mac.sh && rm -rf NetSync.app

# Android（必须 JDK 21；JDK 27 实测失败）
JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home \
ANDROID_HOME=/Users/lvhao/dev/android-sdk \
/Users/lvhao/.gradle/wrapper/dists/gradle-8.9-bin/90cnw93cvbtalezasaz0blq0a/gradle-8.9/bin/gradle \
  -p android assembleDebug
rm -rf android/build android/app/build android/.gradle
```
- 本机没有连接的 Android 设备（`adb devices` 为空），AC-1/3/4/22/23/24/26 的“真机”部分需要在有设备时执行；无设备时用字节精确的虚拟手机脚本验证决策分支（脚本骨架见 §9），但**不能替代**一次真机回归。
- 构建产物：Swift 输出到 `/tmp`；Android 构建后删 `android/build`、`android/app/build`、`android/.gradle`，保持 `git status` 干净。

---

## 9. 复现脚本骨架（测试可直接用）

```bash
# 1) 编译 harness（T3 提交 tests/SwiftHarness/main.swift 后）
swiftc -O macapp/app.swift macapp/server.swift macapp/syncpath.swift \
  macapp/hashcache.swift tests/SwiftHarness/main.swift -o /tmp/netsync-harness

# 2) 启动
export NETSYNC_STATE_DIR=$(mktemp -d)
NETSYNC_TEST_FOLDER=/tmp/netsync-test-folder NETSYNC_TEST_PORT=8899 \
NETSYNC_TEST_TOKEN=test-token /tmp/netsync-harness &

# 3) 清单
curl -s -H 'X-Sync-Token: test-token' 'http://127.0.0.1:8899/api/manifest?folder=f1' | jq .

# 4) 内存峰值
PID=$(pgrep -f netsync-harness)
( while kill -0 $PID; do ps -o rss= -p $PID; sleep 0.02; done > /tmp/rss.txt ) &
curl -s -X PUT -H 'X-Sync-Token: test-token' -H 'X-Mtime: 1700000000000' \
  --data-binary @/tmp/256mb.bin 'http://127.0.0.1:8899/api/file?folder=f1&p=big.bin'
sort -n /tmp/rss.txt | tail -1   # 期望 < 65536
```

> 虚拟手机脚本：用 `Map<String, (bytes, mtime)>` 模拟 Android 的字节精确文件系统，复刻 `SyncEngine.run` 的分支（fast path、`DELETE-LOCAL`、`DELETE-REMOTE`、conflict），服务端用真实 harness。本文 §1.5 的 `.git` 与 NFC 结论就是这样得到的。

---

## 10. 风险与回滚边界

| # | 风险 | 可复现事实/触发条件 | 失败即停 / 回滚 |
|---|---|---|---|
| R1 | 忽略规则上线后误删 | 旧基线含 `.git`，新代码若只改 `collect` 不裁剪 base → `DELETE-REMOTE` | 代码评审必须看到 base 裁剪；任何 AC-3 失败即回滚 T3 |
| R2 | 半截 PUT 被当成成功 | Python 现状实测 1000B/1MB 被 rename；Swift 新实现若漏 `remaining` 校验 | AC-17/AC-28 失败即停；PUT 永不返回 200 除非收满 |
| R3 | 临时文件残留 | 断连/崩溃；数量 = 失败次数 | 残留被忽略、不参与清单；不做自动删除，回滚只需删 `*.netsync-tmp` |
| R4 | 缓存陈旧 | size+mtime 命中（实测 Python） | 必须带 ctime；AC-9/AC-11 失败即停 |
| R5 | NFC 首轮重命名/删除 | 只改 manifest 不改 Android 键（实测触发下载+删除） | AC-22/23 失败即停；不做磁盘改名 |
| R6 | `config.json` 双写损坏 | GUI 与 `mac_server.py` 同时写 | 原子写 + 保存前重读；AC-31/32 失败则回滚 T6 |
| R7 | 8GiB 请求打满磁盘 | 单请求上限；磁盘满返回 500 | 目标文件不动；临时文件删除 |
| R8 | Android 构建环境 | JDK 27 实测 `Unsupported class file major version 71` | 用 JDK 21；CI 需固定 |
| R9 | 清单读目录失败被当成空清单 | `manifest` 返回 `[]` + 500（现状正确） | 客户端收 500 必须整轮 abort；不得把空清单当删除依据 |

**数据安全红线（任何一条不满足，任务不算完成）**
1. 服务端不返回 200 的 PUT，目标文件必须保持原字节。
2. 客户端不得因“远程清单没有”删除一个被忽略规则覆盖的本地路径。
3. 清单读失败必须 500，不能返回空清单。
4. 归一化撞键不得删除任一文件。
5. 文件访问只用 `safeURL`/`safe_target` 解析后的路径，越界一律 400。

---

## 11. 待拍板项（RD 转老板）

| 问题 | 选项 | 建议 |
|---|---|---|
| 合并方式：6 个任务 6 个 PR，还是同一 `feat/netsync-perf` 上 6 个 commit 最后一个 PR？ | A 每任务一 PR；B 单 PR 多 commit | **A**：每个任务可独立回滚，测试报告按 AC 段对齐；若 Orca 只能单工作区，则 B，但 commit 必须分开 |
| body 上限 8GiB 是否够？ | 4GiB / 8GiB / 16GiB | **8GiB**：覆盖手机视频，磁盘保护足够；真有大文件需求再调 |
| `videos` 目录继续不同步？ | 保持忽略 / 纳入 | **保持**：现状与 README 一致；纳入会把 60s 轮询拖垮，应另立项做分块/后台 |
| `.netsyncignore` 是否要 Swift/Android 也支持？ | 只 Python / 三端 | **只 Python**：本次先统一内置表；三端 glob 另立项 |
| T6 是否本迭代做？ | 做 / 推迟 | **做**（60 行，低风险）；若排期紧可最后单独 PR |
| Android 测试设备 | 提供真机 / 只做编译 | **至少一台真机**跑 AC-1/3/23/26；否则这几条只能算“逻辑验证”，不能算验收 |

---

## 12. 交付物与提交

- 本文档：`docs/netsync-perf-plan.md`（未提交；由 T3 研发随首个任务一起提交）。
- 测试脚手架 `tests/SwiftHarness/main.swift` 由 T3 创建并提交。
- 本方案不改任何源码；工作区保持干净（`git status` 无改动，仅本文件 untracked）。
