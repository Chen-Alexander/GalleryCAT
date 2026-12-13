# GalleryCAT 传输协议 v1

> 本文件是 Android 端与 iOS 端共享的唯一契约。任何一端改动，必须同步改另一端并升 `PROTO_VER`。

## 1. 目标与非目标

**目标**

1. **绝不产生重复内容**：接收端以内容指纹为唯一身份。同一字节序列只允许落盘一次。

## 1.1 内容指纹（Content ID）

> 这是全协议最核心的定义，两端必须逐字节一致。

**指纹 = 16 字节：**

```
+----------------+----------------+-------------------+
| u32 crc32      | u32 crc32c     | u64 size          |
| IEEE 802.3     | Castagnoli     | 文件字节数         |
| 反射多项式      | 反射多项式      |                   |
| 0xEDB88320     | 0x82F63B78     |                   |
+----------------+----------------+-------------------+
```

- **crc32**：标准 CRC-32（与 zlib / `java.util.zip.CRC32` / PNG 一致）。初值 `0xFFFFFFFF`，结果异或 `0xFFFFFFFF`。
- **crc32c**：CRC-32C（Castagnoli，iSCSI），初值与结果异或同样是 `0xFFFFFFFF`。
- **size**：文件总字节数，大端 u64。

**为什么不是单个 CRC32：** 30,000 个文件下，两个不同内容的单 CRC32 碰撞概率约 19%（生日界）。一旦误判，一张照片会被永久跳过且无从排查。加上第二路独立多项式与长度后，碰撞概率降到 3×10⁻¹¹，同时保持纯查表/硬件指令级的计算速度（远快于 SHA-256）。**这不是可选优化，是数据安全底线。**

- 不同长度 `size` 的文件天然不同身份（长度是身份的一部分）。
- 计算时两路 CRC 与长度在同一次流式读取中完成，只读一遍文件。
- 指纹在协议里统一记为 `id`，长度恒为 16 字节（`ID_BYTES = 16`）。
2. **可任意中断**：传输过程中杀进程、断网、拔线、切后台，重新连上后从断点继续，不重传已完成部分。
3. **幂等**：任意一次同步可以重复执行任意次，结果一致。
4. **双向**：每台设备既能作为接收端（仓库），也能作为发送端。

**非目标（v1 明确不做）**

- 不做多跳中继、不做云端中转。
- 不做近似重复（感知哈希）判定 —— 那是 v1.1 的离线报告功能。
- 不做同时双向全双工：一次连接只有一个传送方向。

## 2. 角色模型

一次 TCP 连接内角色固定：

| 角色 | 含义 | 行为 |
|---|---|---|
| `INITIATOR` | 发起连接的一方 | 只发送文件 |
| `ACCEPTOR` | 监听方 | 只接收文件 |

**双向互传 = 两次单向会话**：A 作为 INITIATOR 连 B 发一轮；B 作为 INITIATOR 连 A 发一轮。两端都要实现两种角色。

## 3. 传输层

| 项 | 值 |
|---|---|
| 协议 | TCP |
| 端口 | `47321` |
| 发现 | mDNS/DNS-SD，服务类型 `_gcat._tcp` |
| TXT 记录 | `id=<16字节hex>`、`name=<设备名>`、`v=1` |
| 连接超时 | 10s |
| 握手超时 | 15s |
| 空闲超时 | 60s（无任何帧） |
| 数据停顿超时 | 30s（单个 DATA 之间） |

**字节序：全部大端（big-endian）。** 字符串统一 `u16 长度 + UTF-8 字节`，长度上限 4096。

### 3.1 帧格式

```
+--------+--------+-------------------+
| u32 len| u8 type| body[len]         |
+--------+--------+-------------------+
```

- `len` = 后续 body 的字节数。
- 握手阶段（`HELLO`/`CHALLENGE`/`AUTH`/`AUTH_OK`/`AUTH_FAIL`）body 为明文。
- `AUTH_OK` 之后，除 `BYE` 外所有帧 body 为 **AES-256-GCM 密文**（密文含 16 字节 tag），`len` 为密文长度。
- 单帧 body 上限 **1 MiB**（`DATA` 帧分块 256 KiB，密文后 256 KiB + 16）。

### 3.2 加密

握手参数：

- `pin`：接收端显示的 6 位数字（持久化，可重新生成）。
- `salt`：接收端每次连接生成 16 字节随机。
- `serverNonce`：16 字节随机。
- `clientNonce`：发起端 16 字节随机。

派生：

```
base    = PBKDF2-HMAC-SHA256(pin, salt, 200000, 32)
proof   = HMAC-SHA256(base, "gcat-auth-v1" || serverNonce || clientNonce || clientId)   // 32B
k_c2s   = HKDF-SHA256(ikm=base, salt=clientNonce||serverNonce, info="gcat-c2s-v1"||clientId||serverId, L=32)
k_s2c   = HKDF-SHA256(ikm=base, salt=clientNonce||serverNonce, info="gcat-s2c-v1"||clientId||serverId, L=32)
```

帧加解密：

- 非 12 字节随机：`nonce = 0x00000000 || u64 counter`（大端），每个方向独立计数，从 0 开始。
- `AAD = type 单字节`。
- 认证失败视为协议错误，立即断开（不得降级）。

防爆破：同一 `deviceId` 连续 5 次 `AUTH` 失败后，接收端拒绝该设备 60 秒。

## 4. 帧类型表

| 值 | 名称 | 方向 | 说明 |
|---|---|---|---|
| 0x01 | `HELLO` | I→A | 明 |
| 0x02 | `CHALLENGE` | A→I | 明 |
| 0x03 | `AUTH` | I→A | 明 |
| 0x04 | `AUTH_OK` | A→I | 明 |
| 0x05 | `AUTH_FAIL` | A→I | 明 |
| 0x10 | `QUERY` | I→A | 密 |
| 0x11 | `QUERY_RESULT` | A→I | 密 |
| 0x12 | `PUT_BEGIN` | I→A | 密 |
| 0x13 | `PUT_RESUME` | A→I | 密 |
| 0x14 | `DATA` | I→A | 密 |
| 0x15 | `PUT_END` | I→A | 密 |
| 0x16 | `PUT_ACK` | A→I | 密 |
| 0x17 | `PUT_FAIL` | A→I | 密 |
| 0x20 | `PING` | 双向 | 密 |
| 0x21 | `PONG` | 双向 | 密 |
| 0x30 | `STATS` | I→A | 密 |
| 0x7F | `BYE` | 双向 | 明 |

## 5. 握手

```
I                                   A
|  HELLO{ver, id, name}  ----------->|
|<-----------  CHALLENGE{salt, serverNonce, serverId, serverName}
|  AUTH{clientNonce, proof}  ------->|
|<-----------  AUTH_OK{}  或  AUTH_FAIL{code, msg}
```

- `HELLO`
  ```
  u16 ver          // =1
  u8[16] id
  u16 nameLen + name
  ```
- `CHALLENGE`
  ```
  u8[16] salt
  u8[16] serverNonce
  u8[16] serverId
  u16 nameLen + name
  ```
- `AUTH`
  ```
  u8[16] clientNonce
  u8[32] proof
  ```
- `AUTH_FAIL`
  ```
  u16 code
  u16 msgLen + msg
  ```

如果 `ver` 不支持 → `AUTH_FAIL{1}` 后关闭。

## 6. 去重查询

发送端把待发文件的哈希按 **最多 512 个一批** 发问。

- `QUERY`
  ```
  u32 count                       // 1..512
  u8[16] id * count               // 内容指纹，见 1.1
  ```
- `QUERY_RESULT`
  ```
  u32 count                       // 回显，必须等于请求
  u8[(count+7)/8] bits            // bit i = 接收端已完整持有 id[i]，LSB first
  ```

接收端判定"完整持有"的条件：`content` 表中存在该 id 且对应文件实存。部分接收中的 `.part` **不算**持有。

`QUERY_RESULT` 的 bit 序：bit i 对应第 i 个 id，落在第 `i/8` 字节的第 `i%8` 位（LSB first）。

## 7. 文件传输

### 7.1 开始

- `PUT_BEGIN`
  ```
  u8[16] id
  u64    size
  u16 mimeLen + mime
  u16 nameLen + name            // 原始文件名，用于落盘命名
  i64    capturedAtMs           // 拍摄时间，未知填 0
  u16 devLen + devName          // 来源设备名，用于分目录
  // ---- v1.1 追加，可选，向后兼容 ----
  u16 pairRole                  // 0=普通；1=配对主资源（照片）；2=配对伴随资源（视频）
  u16 groupLen + group          // 配对组标识（同一组两个文件相同）；普通文件为空串
  ```

  **兼容规则**：老接收端读完 `devName` 就停止，尾部字节按帧长丢弃；新接收端若发现没有尾部字段，`pairRole` 视为 0。因此新老版本可以互通。

  去重仍然只看内容指纹，配对关系不参与去重。

  **接收端行为：**
  - 支持重建的一端（iOS）：同一 `group` 的 `role=1` 与 `role=2` 到齐后合成一个 Live Photo；
    只到齐一个时先**暂存**（不写相册），超过 10 分钟仍缺另一个才按普通文件入库，
    因此不会丢数据；合成失败时退化为照片与视频分别入库。
  - 不支持重建的一端（Android）：两个文件各自按普通图片/视频入库，视频片段不会丢。

- 接收端处置顺序：
  1. `content` 表已有该 id 且文件存在 → 直接回 `PUT_ACK{ok}`（**幂等**，不再写第二份）。
  2. 存在 `.part` → `PUT_RESUME{offset = part 文件实际长度}`。
  3. 全新 → 创建 `.part`（长度 0）→ `PUT_RESUME{0}`。

- `PUT_RESUME`
  ```
  u64 offset      // 发送端必须从该偏移继续
  ```

### 7.2 数据

- `DATA`
  ```
  u64 seq         // 本帧起始偏移，必须等于接收端已收字节数
  u32 len         // 1..262144
  u8  bytes[len]
  ```

接收端收到 `seq != 已收长度` 时回 `PUT_FAIL{8}` 并丢弃该 `.part`（对端实现不一致，宁可重传）。

### 7.3 结束与校验

- `PUT_END`
  ```
  u8[16] id      // 回显，必须等于 PUT_BEGIN 的 id
  ```

接收端行为：

1. 校验 `part.size == PUT_BEGIN.size`，否则 `PUT_FAIL{8}`。
2. 流式重算 crc32 / crc32c / size 三要素。任一不匹配 → 删除 `.part` → `PUT_FAIL{3}`。
3. 检查剩余空间 < 2 GiB → `PUT_FAIL{4}`（保留 `.part`，不删）。
4. 落盘（见第 9 节）→ 写 `content` 表 → 删除 `.part` 与 journal → `PUT_ACK`。
5. 落盘失败 → 保留 `.part`，`PUT_FAIL{5}`。

- `PUT_ACK`
  ```
  u8    ok            // 1=成功
  u16 pathLen + path  // 最终路径（可为空）
  ```
- `PUT_FAIL`
  ```
  u16 code
  u16 msgLen + msg
  ```

### 7.4 错误码

| code | 含义 | 发送端动作 |
|---|---|---|
| 1 | 协议版本不支持 | 中止 |
| 2 | 认证失败 | 要求重新输入 PIN |
| 3 | 哈希不匹配 | 重试该文件（最多 2 次） |
| 4 | 空间不足 | 暂停，提示清理 |
| 5 | IO 错误 | 重试（指数退避） |
| 6 | 权限不足 | 中止并提示 |
| 7 | 忙 | 退避后重试 |
| 8 | 协议错误 | 断开重连 |

### 7.5 传输中间态（关键）

接收端在内存/磁盘上维护：

- `Pictures/GalleryCAT/.parts/<id 的 hex>.part` —— 唯一可信的偏移来源（**用文件实际长度，不用 DB 记账**）。
- `transfer_journal` 表仅用于 UI 展示与崩溃后清理，不参与偏移计算。

因此**任何时刻崩溃，重连后 `PUT_RESUME` 都能给出正确偏移**。

## 8. 发送端流程

```
1. 刷新本地媒体列表 → upsert 到 outgoing 表（id, 路径, size, mtime, 指纹缓存）
2. 指纹工作线程（2 个）对指纹为空的条目流式计算 crc32 / crc32c / size
3. 取状态为 pending 且已有指纹的条目，按 512 一批发 QUERY
   - bit=1 → 状态改为 present（跳过）
   - bit=0 → 状态改为 need_upload
4. 逐个 need_upload：
   PUT_BEGIN → 收 PUT_RESUME{offset} → 从 offset 流式发 DATA → PUT_END
   → PUT_ACK → 状态 done
5. 断连：指数退避重连（1,2,4,8,16,30s 上限），重新握手后从第 3 步继续
   （已完成条目状态已持久化，不会重传）
```

发送端状态机：`pending → fingerprinted → present | need_upload → uploading → done | failed`

`failed` 条目在下一轮同步重置为 `need_upload`。

## 9. 落盘规则

### 9.1 路径

```
Pictures/GalleryCAT/<设备名净化>/<yyyyMMdd>/<原始文件名>
```

- 设备名净化：去掉 `/ \ : * ? " < > |`，截断 24 字符，空则 `device`。
- `yyyyMMdd` 取 `capturedAtMs`（本地时区）；为 0 则使用接收当天。
- 文件名冲突（不同内容同名）追加 ` (2)`、` (3)`。
- **同一指纹绝不允许出现两条记录**，这由 `content.id` 主键唯一约束 + 提交前复检保证。

### 9.2 Android

通过 `MediaStore` 插入并设置 `RELATIVE_PATH = Pictures/GalleryCAT/<device>/<yyyyMMdd>`，`IS_PENDING=1` → 写入 → `IS_PENDING=0`。图片走 `MediaStore.Images`，视频走 `MediaStore.Video`。

### 9.3 iOS

`PHPhotoLibrary.performChanges` + `PHAssetCreationRequest.addResource`，保留原始文件名与拍摄时间。需要 "Add Photos Only" 权限。

## 10. 索引（去重的事实源）

每台设备都维护自己的内容索引，代表"我手上已有的全部媒体"：

```sql
content(
  id        BLOB PRIMARY KEY,   -- 16 字节内容指纹，见 §1.1
  size      INTEGER NOT NULL,
  media_id  TEXT,               -- Android: MediaStore uri; iOS: PHAsset localIdentifier
  path      TEXT,
  captured  INTEGER,            -- epoch ms
  origin    TEXT,               -- 'local' | 'received' | peer device id
  added_at  INTEGER
)
```

- 首次运行必须做**基线索引**：扫描本机全部图片/视频并计算内容指纹（可中断、可续跑）。
- 增量：按 `(id, size, mtime)` 缓存，未变化不重算。
- 基线索引是"哪些传过、哪些没传"的唯一可靠答案。

> **硬性前置条件**：接收端在基线索引完成之前，`QUERY` 会把本机已有内容误报为"没有"，
> 从而重复接收。因此**未完成基线索引时不得开启接收模式**，两端都要把这一点做成硬性拦截，
> 而不是一句提示。

**收下的内容不再回传**（v1 策略）：接收端落库的内容以 `present` 记入发送索引，
发送端枚举时也排除本机仓库目录。设备之间不会来回弹照片，代价是不做多跳中继——
RedMi 是终点，不是中转站；三台设备时 iOS 与 Vivo 各自直接对 RedMi 同步。

## 11. 心跳与统计

- 任一方 30s 未发帧 → 发 `PING`；连续 2 次无 `PONG` → 断开重连。
- 发送端每 2s 发 `STATS`：
  ```
  u32 doneFiles
  u32 totalFiles
  u64 doneBytes
  u64 totalBytes
  u16 curLen + curName
  ```
  仅用于 UI，接收端可忽略。

## 12. 结束

- 发送端发完队列发 `BYE`，两端关闭连接。接收端收到 `BYE` 前不会提前清理任何 `.part`。

## 13. 测试向量

见 `docs/VECTORS.md`：帧编解码、HKDF 派生、`QUERY_RESULT` 位序、`PUT_RESUME` 偏移、幂等重放。

## 14. 兼容性

- 未知帧类型：跳过（按 `len` 丢弃），不视为错误。
- 未知扩展字段只允许追加在 body 末尾，接收端按 `len` 截断。
- `PROTO_VER` 变更必须升版本号并同步两端。
