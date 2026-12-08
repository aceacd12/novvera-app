# 文库8 v2 API 协议说明

本文记录 Novvera 接入 MewX 官方客户端新版接口（`v2`）所用的传输格式与加密算法，以及这套参数是怎么推导出来的。

- 目标客户端：Wenku8 Android **2.3.0**（versionCode **113**）
- 接口地址：`https://mewx-android.wenku8.app/v2/api`
- 实现位置：`lib/foundation/novel_backend/wenku8_client.dart`

> 旧版中转接口（`wenku8-relay.mewx.org`，表单 + base64）已废弃，v2 不再兼容。

---

## 1. 传输格式

```
POST /v2/api
Content-Type: application/octet-stream
X-WK8-Proto: 2

body = hdr(5) || IV(12) || permute( AES-256-GCM(IN) )
```

| 字段 | 长度 | 说明 |
|---|---|---|
| `hdr` | 5 | `01 00 C9 <chan> 00`，`chan` 固定 `02` |
| `IV` | 12 | 每次请求随机，同时作为 GCM nonce |
| 密文区 | 可变 | 见第 4 节，长度 = `len(IN) + 16` |

响应是裸数据：文本请求返回 XML，封面返回 JPEG。**不是** JSON，也**没有**外层包装。

---

## 2. 密钥链

所有派生都用 `HMAC-SHA256`，没有别的 KDF。

```
R1 = SHA256(cert.der)                       # APK 签名证书
R2 = SHA256(assets/wk8_lut.bin)             # APK 内置查找表

R3 = SHA256( "org.mewx.wenku8" || 00 || R1 || D5 )
D7 = D7A || R2 || KEYC
label = "wk8-rne-epoch-" || 00 || C9 02

master = HMAC( HMAC(R3, D7), label || 01 )
seed   = HMAC( HMAC(IV, master), "req|" || hdr || IV || UA || 01 )
```

其中：

```
UA = "wenku8-android:prod:v2|/v2/api"
```

`seed` 就是本次请求的 **AES-256 密钥**。

### 常量

```
D5   = 81b9bf048177fca3ce53cb4fb48ce0f3
       2d5ccb1ffaeddc22dfd9193c514ce125

D7A  = 2bce9e441d282b4699396e417b4ee223
       f5ecb6e2d3529a6c2e78cbca40a59533

KEYC = 47c3d1f84d971cb2278886bf407e2f84
       245fb05aae3b34e1014539aa0f23b2cd

ST   = 26ae292080f238931964e85f95be339d
       01d087b54ef409384d11fe50c9802f5e

KK   = 4ffbe7cab55fed8a87e5e353b7c52e17
       8ffa6873218421b5f58fd92853301ee9
```

`cert.der`（765 B）和 `wk8_lut.bin`（2048 B）直接取自官方 APK，已内联进 Dart 源码，不依赖运行时读 APK。

---

## 3. 明文块 `IN`

```
IN = ts(8, BE) || ver(4, BE) || SHA256("")(32) || len(4, BE) || text || 00 || K(1) || random(K)
```

| 段 | 长度 | 说明 |
|---|---|---|
| `ts` | 8 | 毫秒时间戳，大端 |
| `ver` | 4 | 客户端 versionCode，`113` |
| 空串哈希 | 32 | 固定 `e3b0c442…b855` |
| `len` | 4 | `text` 的字节长度，大端 |
| `text` | 可变 | 业务查询串，如 `action=novellist&sort=lastupdate&page=1&t=0` |
| 分隔 + 填充 | 2+K | `00`，然后 1 字节 `K`，再跟 `K` 字节随机 |

`K` 取值任意（0–255 都验过），只是让密文长度随机化。

---

## 4. 加密：AES-256-GCM

```
key   = seed              (32 B)
nonce = IV                (12 B)
AAD   = hdr || IV || UA   (不含 "req|" 前缀)
tag   = 128 bit
```

输出是 `ciphertext || tag(16)`，因此密文区长度 = `len(IN) + 16`。

> 注意 `seed` 派生时 AAD 带 `"req|"` 前缀，而 GCM 这里不带 —— 两处不同。

---

## 5. 外层置换层

GCM 输出还要过一层「字节置换 + S 盒替换」，**从原始缓冲区读、写到新位置**（非原地）：

```
n   = len(GCM 输出)
k0  = blk(IV || 0000, 0)
rbx = u32le(k0[0..4]) % n

for i in 0..n-1:
    ks     = blk(IV || 0000, (i >> 4) + 1)[i & 15]
    out[i] = SBOX[ ks ^ data[(i + rbx) % n] ]
```

- `SBOX` 就是标准 **AES S 盒**（官方库里是运行时生成的，不是静态表）
- `blk(in, ctr)` 是自定义 ARX 密钥流，见下

### `blk` 密钥流

16 字节输出，输入只用到前 12 字节（第 13–16 字节不参与）。

```
状态常量 ST (32 B) → 8 个 uint32
密钥常量 KK (32 B) → 8 个 uint32
输入 in[0..12) → 3 个 uint32，第 4 个字丢弃
ctr          → 计数器
```

内部是 **137 条** 32 位运算（加、异或、循环左移 26/8/3/24、逻辑移位），最后一轮边算边输出字节。完整展开在 `_wkBlk()` 里，逐条对照 `libmewx.so` 的反汇编得到。

---

## 6. 封面

v2 **删掉了** `action=book&do=cover`（调用返回 `200` + 空 body）。封面改走图片 CDN：

```
https://img.wenku8.com/image/<aid // 1000>/<aid>/<aid>s.jpg
```

- 必须带 `s` 后缀，`<aid>.jpg` 是 404
- CDN 不校验 `Referer`，也不挑 `User-Agent`
- 书不存在时返回 404，此时显示占位图属正常

---

## 7. 用法

```dart
import 'package:novvera/foundation/novel_backend/wenku8_client.dart';

// 走完整链路：加密 → POST → 返回 XML 文本
final xml = await Wenku8Client.instance.rank('lastupdate', 1);

// 拿原始字节（封面是 JPEG）
final jpg = await Wenku8Client.instance.fetchCoverBytes('3853');
```

自己拼请求时只需两步：

```dart
final body = _wkSeal('action=novellist&sort=lastupdate&page=1&t=0');
// POST body 到 https://mewx-android.wenku8.app/v2/api
// headers: Content-Type: application/octet-stream, X-WK8-Proto: 2
```

### 怎么确认打通了

| 现象 | 含义 |
|---|---|
| `200` + XML | ✅ 完全正确 |
| `403 ENVELOPE_INVALID` | 密钥链 / GCM 参数 / 置换层有误 |
| `401 CLOCK_SKEW` | 加密正确，只是 `ts` 过期（超窗口） |
| `400 Bad request.` | 信封解开了，但 `action` 不合法 |

`CLOCK_SKEW` 其实是好消息 —— 说明除了时间戳以外全都对。

---

## 8. 这套参数是怎么推出来的

整体思路是**分层剥离 + 差分验证**：先拿到「输入 → 输出」的真实样本，再逐层往回拆。

### 8.1 定位加密入口

APK 里 `libmewx.so` 导出 `Java_org_mewx_wenku8_api_internal_NativeEnvelopeBridge_b`。Java 侧只负责传 `(byte[] plain, byte[] arg, int ctr)`，真正的封装全在 native。

用 `objdump` 反汇编后，按「函数被 JNI 入口调用 → 内部有大量 32 位运算 → 末尾有 `AES` 特征常量」筛出三层：

1. 外层字节置换（一张 256 项的表 + 循环移位）
2. AEAD（密钥扩展 + GHASH）
3. ARX 密钥流

### 8.2 动态插桩取样本

静态分析只能看出结构，参数还得靠运行时。用 Frida 在三个位置挂钩，每次请求打印「入参 / 中间值 / 出参」：

- `b()` 的返回值 → 完整信封（16 进制）
- 置换层入口 → GCM 输出
- ARX 调用点 → 密钥流输入（`rdx`）和计数器

固定随机源（把 `urandom` 换成确定性序列）后，同一份明文每次跑出来的中间值完全一致，就能逐字节比对。

### 8.3 先破外层，再破内层

外层是**双射**，可以独立验证：拿真机抓到的 `GCM 输出` 和 `最终信封`，套上「表 + 循环移位」的候选公式，逐字节对。对上之后，这一层就完全确定了 —— 包括 `rbx` 的来源、读取顺序、是否原地覆盖。

剥掉外层剩下的就是纯 AEAD。用同一 `IV` 重放，发现密文与 **AES-CTR（计数器从 `IV||2` 起）** 一致，这直接指向 **GCM**；再补齐 `AAD` 和 tag 长度，整块就闭合了。

### 8.4 回溯密钥链

有了「GCM 密钥 = ?」之后，从 `seed` 往回推：

1. `seed` 依赖 `IV` 和 `master` → 先假设 `master` 是常量，用多个 `IV` 的样本反解
2. `master` 依赖 `R3` 和 `D7` → 在 `.rodata` 里找到 `D5 / D7A / KEYC` 三段常量
3. `R3` 依赖包名和证书哈希 → 证书从 APK 签名块取，包名从 `AndroidManifest` 取
4. 每一环都用「改一个字节看输出怎么变」的方式确认边界

### 8.5 差分确认参数

剩下的是细节参数，靠**受控变量**确定：

- `AAD`：固定明文和 IV，只改 AAD 候选值，看哪个能复现 tag
- 明文布局：对比不同长度请求的 `IN`，确定各字段偏移和字节序
- 填充：对比多次请求的尾部，确认是「长度字节 + 随机」

### 8.6 最终验证

把整条链路用 Python 独立重写一遍（不依赖任何反编译产物），直接打真实接口：

```
action=novellist&sort=lastupdate&page=1&t=0  → 200, 5279 B XML
action=novellist&sort=lastupdate&page=2&t=0  → 200, 5369 B XML
action=book&do=bookinfo&aid=3853             → 200, 365 B XML
```

再把这个 Python 实现的输出作为**已知答案向量**，逐字节对齐 Dart 移植版。两边一致即认为移植无误。

---

## 9. 兼容性说明

这套参数绑定 `versionCode 113`。上游若更换算法或调整常量，需要重新走一遍上面的流程。

已知会随版本变化的部分：`ver` 字段、`UA` 里的版本串、`label` 里的 `C9 02`。
