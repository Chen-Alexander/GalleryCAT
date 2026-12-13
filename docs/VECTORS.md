# 跨端测试向量（Android ⇄ iOS）

> 两端任何一方实现完，都必须用这里的向量自检。对不上就不用往下调网络了。
> 期望值由独立的 Python / JCE 实现生成，不是本工程代码算出来再贴回去的。

## 1. CRC 校验与内容指纹

| 输入 | 算法 | 期望（hex） |
|---|---|---|
| `"123456789"` (ASCII) | CRC-32 IEEE 802.3 | `cbf43926` |
| `"123456789"` (ASCII) | CRC-32C Castagnoli | `e3069283` |

内容指纹 16 字节布局（大端）：

```
crc32(4) | crc32c(4) | size(8)
```

示例：crc32=`0x11223344`、crc32c=`0x55667788`、size=`123456789`（`0x00000000075BCD15`）

```
11 22 33 44 55 66 77 88 00 00 00 00 07 5B CD 15
```

流式与一次性计算结果必须一致（用同一份数据分段喂入校验）。

## 2. 握手派生

固定输入（全部按字节序）：

```
pin         = "123456"
salt        = 000102030405060708090a0b0c0d0e0f
serverNonce = 101112131415161718191a1b1c1d1e1f
clientNonce = 202122232425262728292a2b2c2d2e2f
clientId    = 303132333435363738393a3b3c3d3e3f
serverId    = 404142434445464748494a4b4c4d4e4f
```

派生结果：

| 项 | 期望（hex） |
|---|---|
| `base = PBKDF2-HMAC-SHA256(pin, salt, 200000, 32)` | `56e0f12982d8214698f473a77b69d38525948dfc7fefe58a8594e0447a4f8eea` |
| `proof = HMAC(base, "gcat-auth-v1"‖serverNonce‖clientNonce‖clientId)` | `c590d088e29e5bf3ade0b420c6d0693bc0b3ce0635ad7521f0d7a7bd3d667086` |
| `k_c2s = HKDF(base, clientNonce‖serverNonce, "gcat-c2s-v1"‖clientId‖serverId)` | `c169916cb413f73c76dd62041f41863c51d789d962ec61f99178244919484127` |
| `k_s2c = HKDF(base, clientNonce‖serverNonce, "gcat-s2c-v1"‖clientId‖serverId)` | `023c10250457199a3ebfa63ff6c4f93102197770ca946e25b3a9c7c1f7c1a285` |

> 若这里对不上，先查：PIN 的 UTF-8 编码、PBKDF2 轮数、HKDF 是否用了标准的 extract-then-expand（salt 为 HKDF salt，不是 PBKDF2 的 salt）。

## 3. 首帧加密

```
key    = k_c2s (32 字节，见上)
nonce  = 00000000 00000000 00000000   (12 字节：4 个 0 + 大端 u64 计数器 0)
AAD    = 14                          (帧类型 DATA)
plain  = "hello"
```

期望密文（含 16 字节 GCM tag）：

```
1bc1fd7ea33a24bfd2ff0f9f3b698f3aa1ec2c4914
```

## 4. 帧布局

`DATA`，seq=0，len=5，内容 `"hello"`：

```
body  = 0000000000000000 00000005 68656c6c6f      (17 字节)
帧头  = 00000011 14                               (len=17, type=0x14)
```

`QUERY_RESULT` 位序：count=10，第 0、3、9 个 id 存在 →

```
count = 0000000a
bits  = 09 02
```

（bit i 落在第 `i/8` 字节的第 `i%8` 位，LSB first）

## 5. 幂等与续传语义

| 场景 | 期望行为 |
|---|---|
| 同一 id 第二次 `PUT_BEGIN` | 直接 `PUT_ACK`，不写第二份 |
| `.part` 已有 200000 字节 | `PUT_RESUME{offset=200000}`，从该处继续 |
| `DATA.seq` 与已收字节不符 | `PUT_FAIL{8}`，丢弃半成品 |
| `PUT_END` 时指纹不符 | `PUT_FAIL{3}`，删除半成品 |
| 对端断开后重连 | 重新 `QUERY`，只补传缺失项 |
