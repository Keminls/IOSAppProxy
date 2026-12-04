# IOSAppProxy（原 YTProxy）— 给任意 App 单独挂 SOCKS5 / HTTP 代理

一个通用 dylib：**注入到哪个 App，就只接管那个 App 的 TCP 出站连接**，其余 App 完全不受影响（它们身上没有这个库）。支持 **SOCKS5** 和 **HTTP（CONNECT 隧道）** 两种代理，可在 App 内随时切换。

**没有任何 App 白名单。** 会话层、socket 层、视频转发都是按「行为」判断的，不认 bundle id、不认域名，所以同一份 dylib 可以注入任何 App（YouTube、X、Instagram、Telegram、某个企业内部 App 都行）。唯一带名单的是视频转发的第一档判定，而它还有「路径线索」和「全量改写」两级兜底。

**装完是「什么都没做」的状态**：代理开关、阻断 QUIC、视频转发全部默认关闭，Hook 范围默认「全部镜像」。打开代理开关之前，App 的行为与没装完全一致。

关键点：**配置是每个 App 各存一份**的。因为偏好写在各 App 自己的沙盒里，所以同一个 dylib 注入到两个 App，可以给它们配不同的代理服务器，互不干扰。

## 文件说明

| 文件 | 作用 |
|---|---|
| `Tweak.xm` | 入口：hook 引擎探测、connect/getaddrinfo/sendto/sendmsg 改写、初始化 |
| `YTProxyConfig.h/.m` | 配置模型（协议 / 开关 / 服务器 / Hook 范围），读写每个 App 自己的 `com.ytproxy.prefs` |
| `YTPHookConfig.h/.m` | 给 hook 用的**纯 C 配置快照**。hook 里绝不碰 ObjC / NSUserDefaults |
| `YTPTunnel.h/.m` | SOCKS5 握手、IP→域名表、内网判断、连通性测试（hook 和界面共用） |
| `YTPSessionProxy.h/.m` | **会话层**：swizzle `NSURLSessionConfiguration` 的工厂方法与 `connectionProxyDictionary`，把代理字典塞进去。帖子 / 接口 / 图片全靠这一层 |
| `YTPMediaRelay.h/.m` | **视频转发**：改写 `AVURLAsset` 的媒体地址到 `127.0.0.1`，字节由带代理的 `NSURLSession` 取回再转给播放器（含 m3u8 清单与分片改写、Range 处理） |
| `YTPLocalProxy.h/.m` | 本机端口接管（v1.7 起）+ 系统代理指向自己的监听（v1.8.1 起，**已证伪**，只留作诊断） |
| `YTPProbe.h/.m` | 后台自检：计数器心跳、并发隧道探测、真实 HTTPS 端到端自检 |
| `YTPNotifier.h/.m` | 启用 / 停用时的本地通知 |
| `YTPGestureController.h/.m` | 双指长按手势、设置界面弹出、toast |
| `YTProxySettingsViewController.h/.m` | 设置界面：开关 / 服务器 / 高级 / 诊断 |
| `YTPLog.h/.m` | 启动检查点日志，写 `<App 沙盒>/Library/Caches/IOSAppProxy.log`（路径会多级回退），闪退后靠它定位 |
| `fishhook/fishhook.c/.h` | 上游源码，**v1.4.0 起不再参与编译**。iOS 15+ 的 chained fixups 会让它读越界，留着只作参考 |
| `IOSAppProxy.plist` | MobileSubstrate 的注入过滤。`make package` 打 deb 时**必须**有它，否则 staging 阶段直接报 `missing a filter property list` |
| `Makefile` | Theos 构建脚本，arm64 + arm64e，iOS 14+ |
| `control` | deb 元信息 |
| `.github/workflows/build.yml` | 没有 Mac 就用 GitHub Actions 云端编译 |
| `scripts/collect-artifacts.sh` | CI 里收集 dylib 并按架构切片（排除 `.dSYM` 里的调试符号文件） |

> 关于 `IOSAppProxy.plist`：它**只影响 deb 的注入范围**，不影响 dylib。TrollFools / LCSign / 轻松签这类注入方式直接往 App 的 Mach-O 里写 `LC_LOAD_DYLIB`，根本不读 Filter——注入谁就只在谁里面加载。但 Theos 在 `make package` 时强制要求存在这个文件，所以必须留着。
>
> 默认只写了 `com.google.ios.youtube`。想换成别的 App，改里面的 bundle id；留空数组 `() ` 等于全机接管所有 App 的 TCP，别那么干。

## 怎么打包出 dylib

### 方式一：GitHub Actions（没有 Mac 就走这条）

1. 新建一个 GitHub 仓库，把本目录**全部内容**推上去（含 `.github/workflows/build.yml`）；
2. 仓库页 → **Actions** → 左侧选 `Build` → 右上 **Run workflow**；
3. 大约 3 分钟后，进这次 run 的页面，底部 **Artifacts** 下载 `dylib`；
4. 解压后有这些产物：
   - `IOSAppProxy.dylib` ← 直接拿去注入（= `IOSAppProxy-arm64.dylib`）
   - `IOSAppProxy-arm64.dylib` / `IOSAppProxy-arm64e.dylib` ← 两个切片。**iPhone XS 及以后的机型，App 进程是 arm64e，请用 arm64e 版**（用 arm64 版会「一处都没换上」，代理不生效）
   - `IOSAppProxy-safe-arm64.dylib` / `IOSAppProxy-safe-arm64e.dylib` ← **安全模式**，完全不 hook，只挂设置界面，用来二分定位闪退
   - `*.deb` ← 越狱用（rootless）

Actions 里跑的实际命令是：

```bash
make clean package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1   # 完整版
make clean && make package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1 SAFE_MODE=1  # 安全模式
```

### 方式二：本地 macOS + Theos

```bash
# 一次性准备
brew install ldid xz
git clone --recursive https://github.com/theos/theos.git ~/theos
export THEOS=~/theos

# 编译（rootless 越狱）
make clean package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1

# rootful 越狱（unc0ver / checkra1n 老设备）
make clean package FINALPACKAGE=1
```

产物位置：

- deb：`packages/com.keminl.iosappproxy_1.5.1_iphoneos-arm.deb`
- **dylib**：`.theos/obj/iphoneos.arm64/IOSAppProxy.dylib`（arm64e 在 `.theos/obj/iphoneos.arm64e/`）
- 想快速找：`find .theos/obj -name "*.dylib"`

只想出 dylib、不要 deb：`make`（不带 package）。

### 方式三：只要 dylib，不要 Theos

v1.3.0 起工程里已经没有 Logos 语法（没有 `%hook` / `%ctor`），全靠 `__attribute__((constructor))` 和运行时 `dlopen`/`dlsym`，所以理论上可以用 Xcode 建一个 iOS Dynamic Library target，把 5 个源文件丢进去直接编。但仍推荐走 Theos：codesign / 打包 deb / 多架构这些活它都替你做了。

## 安装 / 注入

**TrollFools（TrollStore，不越狱）**
打开 TrollFools → 找到目标 App → 添加 → 选 `IOSAppProxy-arm64e.dylib`（较新机型）或 `IOSAppProxy-arm64.dylib` → 注入。App 右侧计数 +1 即成功。想再挂第二个 App，重复一遍即可。

**越狱**
Sileo 装 deb（注意：deb 方式需要 Filter，见下），或手动把 dylib 丢进
`/var/jb/Library/MobileSubstrate/DynamicLibraries/`（rootless）/
`/Library/MobileSubstrate/DynamicLibraries/`（rootful），然后 `ldrestart`。

**deb 方式的注入范围**
改 `IOSAppProxy.plist` 里的 bundle id 数组即可（一个 App 写一个，可写多个）：

```xml
{ Filter = { Bundles = ( "com.google.ios.youtube", "com.tencent.xin" ); }; }
```

写成空数组 `()` 就是全机生效（所有 App 的 TCP 都走代理），那不是你要的效果。

## 使用

在目标 App 里 **双指长按屏幕 0.5 秒**，弹出设置界面（会有一记轻震反馈）。设置界面分四块：

| 分组 | 内容 |
|---|---|
| 开关 | 「启用代理」一拨即生效；副标题显示当前生效的 `服务器:端口` 和开关状态 |
| 代理服务器 | **协议（SOCKS5 / HTTP）**、服务器（IP 或域名）、端口、用户名、密码；改完点右上角「保存」 |
| 高级 | 阻断 QUIC（拒掉 UDP 443，逼 App 回落 TCP）；**视频转发**（AVFoundation 媒体走本机端口）；**全量改写视频地址**（判定兜底）；**启动提示**；**Hook 范围**（全部镜像 / 仅主程序 / 关闭） |
| 诊断 | **日志等级**（无 / 基本 / 完整）；「测速与出口信息」先量到代理的握手、再用真实 HTTPS 取出口 IP / 地区 / 节点；「端到端自检」看四段耗时；「查看运行日志」「清空日志」「恢复默认设置」 |

- 开关、QUIC、视频转发、日志等级都是**立即生效**的（视频转发在下一个 asset 创建时生效）。
- 服务器 / 端口 / 账号密码改完必须点「保存」，并且**重启 App** 才生效 —— NSURLSession 的代理字典在 session 建立时就固定了。

### 默认值

| 项 | 默认 | 说明 |
|---|---|---|
| 启用代理 | 关 | 打开之前不影响任何请求 |
| 阻断 QUIC | 关 | 只在确认「代理生效但流量仍走 UDP」时才需要 |
| 视频转发 | 关 | 打开后视频才会经代理；不看视频的 App 没必要开 |
| 全量改写视频地址 | 关 | 只在视频仍直连、且地址看不出是媒体时开 |
| 日志等级 | 基本 | 只写启动骨架与异常；排查时切「完整」，要彻底安静切「无」 |
| 启动提示 | 开 | 每次进 App 提示一次：`已连接代理：socks5://192.168.3.9:7891，延迟 25 ms` |
| Hook 范围 | 全部镜像 | 覆盖最全；出问题时可收窄到「仅主程序」或「关闭」 |
- 服务器 / 端口 / 账号密码改完必须点「保存」。
- 底部 toast 会回显生效的 `host:port`。
- 界面底部会显示当前 App 的 bundle id 和当前 hook 引擎，方便确认自己在改哪一份配置、走的是哪条路。

配置落在各自 App 容器里的 `Library/Preferences/com.ytproxy.prefs.plist`（`YTProxyConfig.m` 里的 `kPrefsSuiteName`）。如果 App 自己还没有配置，会退回读老版本的全局默认值：

```objc
static NSString *const kLegacyGlobalPrefsPath = @"/var/mobile/Library/Preferences/com.ytproxy.plist";
```

**注意优先级**：App 沙盒里有配置就用沙盒的，没有才读这个全局文件。所以想给所有 App 一个统一默认值，就放一个全局 plist；某个 App 一旦在设置界面里保存过，就用自己的那份，不会互相覆盖。

## 名字

v1.5.0 起对外名字统一成 **IOSAppProxy**：`Makefile` 的 `TWEAK_NAME`、deb 的 `Package` / `Name`、过滤 plist（`IOSAppProxy.plist`）、CI 产物（`IOSAppProxy-*.dylib`）、日志文件名（`IOSAppProxy.log`）。

源码文件名仍是 `YTP*` 前缀（`Tweak.xm`、`YTProxyConfig.m`、`YTPTunnel.m` …），这是内部符号，不影响任何使用。想整体改名再改 `Makefile` 的 `TWEAK_NAME` 和 `control` 就行。

## 四层架构（覆盖面从外到内）

| 层 | 管什么 | 怎么做 | 实测命中 |
|---|---|---|---|
| **会话层** | `NSURLSession` 的请求：接口、图片、网页资源 | swizzle `NSURLSessionConfiguration` 的三个工厂方法 + `connectionProxyDictionary` 的 getter/setter | 绝大多数 App 的主力流量 |
| **视频转发** | AVFoundation 的媒体：m3u8 / 分片 / mp4 / 音频 | hook `AVURLAsset` 两个 URL 入口，把地址改写到本机 HTTP 服务，字节用带代理字典的 `NSURLSession` 取回 | 只要媒体在本进程加载就覆盖 |
| **隧道层** | 自己建 TCP 的应用：Cronet、WebRTC、自定义 SDK | `__got` / `__auth_got` 槽位重绑定，改 `connect` / `getaddrinfo` | 看 App；很多 App 命中 0（CFNetwork 自建连接不经过这些符号） |
| **系统代理层** | 会读 `CFNetworkCopySystemProxySettings` 的第三方库 | 同一套槽位重绑定 + 单符号 inline 兜底，返回指向本机监听端口 | 少数；X 实测被问 20 次、0 连接进来 |

四层互不依赖，任何一层没挂上都不影响其它层。设置界面「开关」分组的页脚会把四层各自的状态和读数列出来，就是为了「哪一层没生效」一眼可见，不用翻日志。

## 注入到一个新 App 怎么调

按下面的顺序走，基本一次就能定位到层：

1. 只开「启用代理」，看首页 / 列表能不能刷新 —— 会话层覆盖大多数 App；
2. 视频不行，开「视频转发」；
3. 日志里 `媒体入口 >0 但改写 0`，再开「全量改写视频地址」；
4. 如果仍有流量走直连（日志里 `connect 命中` 在涨、但请求失败），开「阻断 QUIC」排除 UDP 443；
5. 判断网络层是否真的通：**诊断 → 测速与出口信息**。出口 IP 是代理的，说明这层通了，问题在应用层；
6. 出现闪退：Hook 范围先收窄到「仅主程序」，仍然闪退就设成「关闭」—— 设置界面还在，可以从里面看日志、清日志。

## 视频为什么播不了，以及 v1.9 / v2.0 怎么修的

现象：帖子、图片、接口全正常，代理日志里 `api.x.com`、`pbs.twimg.com` 都是几百毫秒的 200，**只有视频一直转圈**。

原因：`connectionProxyDictionary` 只作用于 `NSURLSession`。视频是 **AVFoundation** 加载的 —— `AVPlayer` / `AVURLAsset` 用自己的网络栈取 m3u8 与分片，完全不看那个字典。于是同一份配置下「接口走代理、视频直连」，直连在国内必然失败。这跟代理协议（SOCKS5 / HTTP）、跟要不要开低层 `connect` 重定向都无关。

1.8.2 加了一版**只观察不改行为**的探针，`IOSAppProxy-19.log` 给出了硬证据：

```
media: AVURLAsset(类方法) → https://video.twimg.com/amplify_video/.../pl/xxx.m3u8
```

一轮浏览出现 20 次，全部在 X 自己的进程里。同时那份日志也把另一条路彻底否掉了：把 `CFNetworkCopySystemProxySettings` 的返回值改成自己的监听端口，被查询 14 次、**一条连接都没进来**（`隧道累计=0`），说明它不是 CFNetwork 做代理决策的入口。

1.9.0 的做法（与隔壁 PerAppProxy 的 dev.24/25 同一思路）：

1. 本进程内监听 `127.0.0.1` 的随机端口，把媒体地址改写成 `http://127.0.0.1:<端口>/v/<原始地址的 base64url>`；
2. 播放器用普通 HTTP 取流，插件用**带代理字典的 `NSURLSession`** 把字节拉回来再转发；
3. m3u8 里的分片、`#EXT-X-KEY`、`#EXT-X-MAP` 的 URI 一并改写，整条链路都在代理里；
4. `Range` 透传；上游忽略 `Range` 回 200 时自己切片，不然一个长视频就能把堆撑爆。

为什么**不用** `AVAssetResourceLoader`：隔壁在 dev.22 / dev.23 试过两次都失败（dev.22 改写 34 次、回填 0 次；dev.23 改写 57、接管 57、取数 0），结论是这个 App 根本不用我们改写过的那个 asset 实例去加载媒体，任何「自定义 scheme + resource loader」的方案都不会生效。本地 HTTP 服务不依赖这一点。

几条必须守住的细节（都是踩过的坑）：

- **只改视频**：白名单限定 `video.twimg.com` / `*.twimg.com` / `googlevideo.com` / `fbcdn.net` 等媒体 CDN 与 `.m3u8/.mp4/.m4s/.ts` 等后缀。早期改写进程内**所有** `AVURLAsset`，App 里任何检查 `asset.URL` 的代码都会拿到意料之外的地址 —— 这是「开了这个开关就闪退」的直接原因。
- **不 hook `AVPlayerItem` / `AVPlayer`**：它们对功能没有贡献（改写发生在 asset 创建时），却插在播放器最热的初始化路径上，还会去碰 App 自己的 `AVAsset` 子类；Swift 的 `precondition`/`fatalError` 抛 `SIGTRAP/SIGILL`，`@try` 抓不到。
- **`SO_NOSIGPIPE`**：播放器 seek / 切码率会直接断掉正在取的分片连接，我们这边还在 `send`，没有这个选项就会被 `SIGPIPE` 打死（表现是「播一会儿闪退」）。用 `SO_NOSIGPIPE` 而不是 `signal(SIGPIPE, SIG_IGN)`，后者会改掉宿主 App 的进程级行为。
- **并发 8 + 排队**：每连接一个线程，超上限在 accept 侧等信号量（内核 backlog 接住），而不是回 503 —— 回 503 会让播放器把分片当失败。
- **一个连接一个请求就关**：keep-alive 会让线程停在 `recv()`，播放一个视频开好几条连接，很快打满上限。
- **失败回退原地址**：改写环节任何异常都退回原始 URL，宁可这条视频不走代理，也不让 asset 初始化失败。

怎么确认它在工作：设置界面「高级 → 视频转发」下面有几行读数，判读顺序是「哪一级先变成 0」：

| 读数 | 含义 | 下一步 |
|---|---|---|
| 入口 0 | 还没播放过，或媒体加载不在本进程 | 播一个视频再看 |
| 入口 >0，改写 0 | 域名 / 后缀不在白名单 | 看 `video:` 行，把域名补进 `ytp_mr_host_is_media` |
| 改写 >0，收请求 0 | 地址改了但本地服务没收到 | 多为 ATS 拦了明文 loopback（找 `-1022`） |
| 收请求 >0，成功 0 | 收到请求但上游取流全失败 | 看「最后一次失败」：403 / 超时 / 代理不通 |
| 成功 >0 | 转发链路全通 | 画面仍不出则不是网络问题 |

已知边界：

- **DRM / FairPlay 流**（`#EXT-X-KEY:URI="skd://..."`）：密钥请求走的是另一套接口，改写媒体地址对它没有意义，这类流只能直连。
- **宿主 App 禁止明文 loopback**：功能会停在「改写 >0、收请求 0」，日志里找 `-1022`（ATS）。关掉视频转发即可，其它层不受影响。
- **WKWebView / 网页进程**：网页流量跑在 `com.apple.WebKit.Networking` 独立进程里，进程内 hook 到不了。
- **App 自带的加密 DNS / DoH**：域名不经系统解析器，隧道层拿不到域名，只能按 IP 连（仍走代理，但少了按域名选路的好处）。

## 实现要点

1. **`connect()` 重定向**：拿到目标 `sockaddr_in` 后改写成代理地址，连上后在同一 fd 上完成 SOCKS5 握手，成功即向调用方返回 0。调用方以为连的是原服务器，实际是隧道。
2. **`getaddrinfo()` 记域名**：维护 IP→域名表，`connect` 时反查，命中就发 `ATYP=0x03` 域名请求，交给代理解析，避免本地 DNS 泄露。
3. **拒掉 QUIC**：YouTube、部分 Google 系 App 默认走 HTTP/3（UDP 443）。`sendto` / `sendmsg` / `connect` 上对 UDP:443 返回 `ECONNREFUSED`，客户端探测失败后回落 TCP。不想拦就把 `blockQUIC` 改成 NO（但 UDP 会直连泄露）。
4. **绕过清单**：127/8、10/8、172.16/12、192.168/16、169.254/16、100.64/10、组播，以及代理服务器自身，全部直连，避免环路、避免把内网流量也塞进代理。
5. **非阻塞 socket**：握手期间临时清 `O_NONBLOCK` 并设 3 秒收发超时，完成后恢复原标志，尽量不干扰上层 select/poll。
6. **上下文隔离**：所有状态都是进程内的，不写系统级配置、不装 VPN、不建 utun，所以 App 的 VPN 检测（看接口列表）看不到任何东西。
7. **HTTP 代理**：走 `CONNECT host:port HTTP/1.1` 隧道，有账号就带 `Proxy-Authorization: Basic base64(user:pass)`。读响应头是**逐字节**读到空行，因为 socket 没有 ungetc，多读一个字节就会把后面的 TLS 数据吃掉。非 2xx 视为失败，同样 fail-open 回落直连。
8. **手势入口不依赖 hook**：`UILongPressGestureRecognizer`（2 指、0.5 秒）挂在宿主 key window 上，`cancelsTouchesInView = NO` 且允许与 App 自己的手势并行，所以不会吃掉 App 的双指缩放 / 拖拽；没有 ElleKit 的 TrollStore 环境也能呼出设置。

## 已知限制

- **IPv6 不代理**：目标为 `AF_INET6` 时直接放行。有原生 IPv6 的网络可能被绕过。要堵死就在 `ytp_connect` 里对 v6 返回 `ENETUNREACH` 逼它回落 v4，或路由器关 v6。
- **同步握手**：占用发起连接的线程，代理不通最多卡 3 秒；卡完会 `fail-open` 回落直连，不会把 App 网络打死。
- **只管 TCP**：原生 UDP 业务（游戏、BT）不代理。HTTP 代理只做 CONNECT 隧道（HTTPS / 任意 TCP 都能穿），不做 absolute-URI 形式的明文转发。
- **不再依赖 Substrate/ElleKit 加载**：v1.2.0 起不链接 `libsubstrate`，改为运行时 `dlopen` 探测 ElleKit / Substrate / libhooker。找不到 hook 引擎时只打日志、不接管网络，**不会再闪退**。这也顺带解决了「注入器只搬 dylib 不搬依赖 → dyld 找不到 libsubstrate → App 秒退」这个最常见的坑。
- **密码明文**：prefs plist 里是明文，别截图外发。
- **体积约 300KB**：arm64e 切片 305KB。拆开看 `__text`（机器码）约 119KB、`__cstring` + `__ustring`（中文提示文案）约 19KB、ObjC 元数据（类名/方法名/类型编码）约 50KB、`__LINKEDIT`（符号表 + 代码签名）约 27KB。大头是**完整的设置界面（UIKit）和五层 hook**，不是可优化的热点。试过 `-Os`（被 Theos 固定追加的 `-O2` 覆盖）、`-Wl,-x`（链接顺序吃掉）、产物 `strip -x`（符号几乎都是导出符号，去不掉），三次实测均无收益，已撤回。源码注释不进二进制，按需求保留。要显著变小只能砍功能（比如去掉可视化设置页），不划算。
- **系统浏览器里的网页不代理，且无解**：App 把链接交给 Safari（`openURL`）或
  `SFSafariViewController` 之后，页面在 `com.apple.mobilesafari` /
  `com.apple.SafariViewService` 进程里加载，网络也由那个进程发起。
  TrollFools / 自签注入只往**一个** App 的 Mach-O 里写 `LC_LOAD_DYLIB`，
  那两个进程里没有我们的代码，hook 自然不存在。
  唯一的完整解法是**系统级代理**（VPN / Shadowrocket / Clash 的 TUN 或全局模式）。
  越狱 + 用 deb 安装时，可把下面两个 bundle 加进 `IOSAppProxy.plist` 的 `Bundles`，
  让 dylib 也进那两个进程（进去之后各自还有一份独立配置，要在 Safari 里
  双指长按打开设置并自己启用）：
  `com.apple.mobilesafari`、`com.apple.SafariViewService`。
  日志里带 `ext:` 的行就是被交出去的那些链接。


## 兼容性

| 环境 | 能不能用 | 走哪条路 |
|---|---|---|
| 越狱设备（Dopamine / palera1n 等） | ✅ 完整功能 | ElleKit 提供 `MSHookFunction`，inline hook 全覆盖 |
| TrollStore + TrollFools（iOS ≤ 17.0） | ⚠️ 能用，功能打折 | 没有 hook 引擎，退回「Mach-O 槽位重绑定」（扫 `__got` / `__auth_got`，兼容 iOS 15+ 的 chained fixups）。能覆盖所有把符号走了导入表的调用。**arm64e 进程请注入 arm64e 切片**，否则认证槽位没法签名，一处也换不上 |
| 自签重打包（Sideloadly / Esign） | ⚠️ 同上 | 注入后重签 IPA，同样走槽位重绑定 |
| iOS 18 及以上 | ❌ TrollStore 不可用 | 官方注入链路已经没了，只能自签重打包，或等越狱 |

**关于 iPhone 17 / iOS 27**：TrollStore 的上限是 iOS 17.0，iOS 27 上没有任何注入器可用。要在新机上跑，唯一现实路径是把 dylib 注入到一个已解密的 YouTube IPA 里，再用自己的证书重签安装（Esign / Sideloadly）。本工程编译时已经保留 **arm64e** 切片，`minos` 是 14.0，所以二进制本身在 iOS 27 / A19 上能加载；能不能真的接管流量，取决于那时 YouTube 是否还通过 `connect()` 出网。

## 注入后闪退怎么查

### 第一步：先确认 dylib 有没有被加载

v1.4.0 起，dylib 一进构造函数就把检查点写进 App 自己的沙盒：

```
<App 容器>/Library/Caches/IOSAppProxy.log
```

用 Filza 打开 `/var/mobile/Containers/Data/Application/`，按修改时间找最新的那个目录，进去看 `Library/Caches/IOSAppProxy.log`。
或者进 App 后双指长按 →「诊断」→「查看运行日志」→「复制」。

| 日志情况 | 结论 |
|---|---|
| 文件根本不存在 | dylib 没被加载。问题在注入 / 签名 / 架构，跟代码无关 |
| 开头有 `==== IOSAppProxy 1.5.1 启动 ====`，停在某个 `ctor:` 行 | 就死在那一行，按最后一行定位 |
| 有 `ctor: 初始化结束`，之后才崩 | 已经起来过了，问题在 hook 生效后对 App 的影响 |
| 有 `ui: 手势已就绪` / `ui: 引擎=...` | 启动流程全通，后面的崩溃跟加载无关 |

### 第二步：用安全模式二分（最快的一步）

Actions 产物里现在有两个：

- `IOSAppProxy-arm64e.dylib`：完整版，带 hook
- `IOSAppProxy-safe-arm64e.dylib`：安全模式，**一个字节都不 hook**，只挂设置界面

| 安全版 | 完整版 | 结论 |
|---|---|---|
| 不闪退 | 闪退 | hook 代码的问题，把 `IOSAppProxy.log` 贴出来 |
| 闪退 | 闪退 | 注入 / 签名 / 依赖的问题，别在代码里找 |

### 第三步：看 .ips

设置 → 隐私与安全性 → 分析与改进 → 分析数据 → 找 App 名的 `.ips`。看 `Exception Type` 和 `termination reason`：

| 日志特征 | 原因 | 处理 |
|---|---|---|
| `Library not loaded: ...libsubstrate.dylib` | dylib 硬链接了 substrate，注入器没搬依赖 | 用 v1.3.0+ 的产物（已改成运行时 dlsym） |
| `invalid code signature` / `Code Signature Invalid` | 注入后没重签 | TrollFools 重新注入让它自己签；自签重打包记得勾签名 |
| `EXC_BAD_ACCESS` 落在 `dyld` / `_dyld_start`，且日志文件为空 | 加载阶段就崩了 | 依赖 / 签名 / 架构问题 |
| `EXC_CRASH (SIGKILL)`，`termination reason: 0x8badf00d` | 启动超时被看门狗杀掉 | 最常见原因是代理不可达，把每条连接堵住拖垮启动。v1.4.0 已改默认关闭 + 3 秒超时 + 失败回落直连 |
| 调用栈里有 `ytp_connect` / `ytp_getaddrinfo` | 钩子逻辑问题 | 把栈和 `IOSAppProxy.log` 一起贴出来 |

### 卡在「起不来」时的一键急救

如果配置里代理是开的、而且地址不可达，App 可能一启动就卡死，连设置界面都进不去。用 Filza 删掉这个文件，配置就回到「代理关闭」：

```
/var/mobile/Containers/Data/Application/<App UUID>/Library/Preferences/com.ytproxy.prefs.plist
```

v1.4.0 之后一般用不上这招——代理连不上会 `fail-open` 直接回落直连，不会再把 App 的网络打死。

## 调试

```bash
log stream --predicate 'eventMessage CONTAINS "IOSAppProxy"' --level debug
```

正常应看到：

```
[IOSAppProxy] ==== IOSAppProxy 1.5.1 启动 ====
[IOSAppProxy] ctor: pid=1234 safeMode=0 mainThread=1
[IOSAppProxy] ctor: 初始化结束
[IOSAppProxy] ui: 配置 enabled=1 scope=全部镜像 type=socks5 host=192.168.3.9 port=7891
[IOSAppProxy] hook: 开始安装（范围=全部镜像 enabled=1 socks5 192.168.3.9:7891）
[IOSAppProxy] hook: 没有 inline hook 引擎，改用槽位重绑定
[IOSAppProxy] got: 扫描 168 个镜像，替换 12 处，认证段 6 个，认证槽位跳过 0 个
[IOSAppProxy] ui: 引擎=槽位重绑定（12 处）
[IOSAppProxy] ui: 手势已就绪
```

看到 `引擎=未挂载` 说明一处都没换上，代理不会生效（界面还能用）。最常见的两种原因：

- `got: 命中的都是 arm64e 认证槽位` → 注入的是 arm64 版 dylib，换 `IOSAppProxy-arm64e.dylib`；
- 镜像里根本没有可改写的导入槽位（App 用了静态链接或自己的网络栈）→ 把「Hook 范围」改成「全部镜像」再试。

连不上按这个顺序查：手机能否直连代理（`nc -vz 192.168.3.9 7891`）→ 代理是否允许局域网接入（Clash 系注意"允许局域网连接"开关）→ 是否只监听 127.0.0.1 → 改完配置有没有杀掉 App 重开（已建立的连接不会迁移）。

## 更新记录

### v2.3.8

- **删除重复的「端到端检测」**：它和顶部状态卡的「延迟与出口检测」都是经代理发真实 HTTPS + 取出口信息，结论重复且结果只在日志里。设置页移除该入口，同时删掉启动 3 秒的自动自检（`self:` 系列日志）；启动连通性仍由启动提示负责，手动检测保留「延迟与出口检测」一项。
- **合并重复的握手实现**：测速的 `ytp_run_proxy_test_inner` 与后台探测的 `YTPProbeOnce` 原本是两份近乎相同的「解析 → 建连 → 握手」代码，现在抽成同一个核心，对外文案与返回值不变。
- **网页组件识别补位**：用户确认打开过网页但日志没有浏览器记录，说明 X 未走 `openURL` / `presentViewController`。新增 `WKWebView loadRequest:` 与 `SFSafariViewController viewDidAppear:` 两个观察点，并延迟重试安装（WebKit / SafariServices 可能懒加载），日志会写明页面由哪个组件、哪个进程加载。

### v2.3.7

- **修复日志页偶发「日志编码异常」**：日志写入按 UTF-8 字符边界截断，不再把半个汉字写进文件；日志页读尾部时多读 8 字节并对齐到换行边界，64KB 切点落在汉字中间也不会让整段解码失败。极端情况下退回本次会话的内存缓冲，不再整页空白。
- **系统浏览器组件可识别**：X 的「网页」不走 `openURL`，而是直接呈现 `SFSafariViewController`，页面在 SafariViewService 独立进程渲染，本插件的网络 hook 覆盖不到。现在呈现这类组件时会记一行 `ext: 呈现 … → 系统浏览器组件（独立进程，不走本代理）`，日志里能直接确认，不用再猜。

### v2.3.6

- **重连提示与启动格式统一**：网络监控确认代理恢复后，不再只弹一句短 toast，而是和启动成功一样显示两行——第一行「代理已连接，延迟 Nms」，第二行服务器地址。后台恢复时会把提示留到回到前台再显示，不会漏。
- **断开提示保持「代理已断开」**：确认连接正常时会清除断开提示的冷却，保证下一次真的断开时一定能提示。熔断恢复、连接成功恢复也统一走这套提示。
- **启动失败文案**：「代理连不上」改为「代理连接失败」。同时对设置界面、自检结果、测试结论中的白话描述做了统一正式化（如「测速」→「检测」、「代理没开」→「代理未启用」、「机场」等服务表述改为中性说法），不改变任何行为。
- **修复**：代理未启用时，监控初始化原本会在主队列上同步等待主队列，存在启动卡死风险；现在主队列上直接执行。

### v2.3.5

- **网络波动自动重连**：代理连不上以后不再只有「杀进程重开」或「熔断后每 8 秒探一次」两条路。新增常驻监控：用 `SCNetworkReachability` 盯住代理地址，网络变化 / 切回前台立刻复查；探测失败按 10/20/30…/60 秒退避重试，不通也不会一直耗网络。一旦探测成功，**自动清 DNS 缓存、清熔断、重建本机监听，并弹一次「代理已恢复」**，不用回设置里手动开关。
- 启动探测的结论现在会作为监控初始状态：启动时连不上 → 静默记为 down（启动提示照旧弹「代理连不上」），之后代理恢复才弹得出「代理已恢复」。**关掉「启动提示」只影响提示，不影响自动重连。**
- 提示仍沿用「代理已断开 / 代理已恢复」的状态翻转 + 60 秒冷却，网络抖动不会刷屏。

### v2.3.3

- **启动连不上会提醒，没开代理不提醒**：每次打开 App 都探测一次——代理开着就连得上报「已连接，延迟 Nms」、连不上报「代理连不上 / 地址」，均为 4 秒提示且**不设冷却**；代理没开时启动完全静默，不弹任何提示。后台被系统拉起仍保留 10 分钟冷却（那不是用户在打开 App）。
- **体积**：试过 `-Wl,-x`（被 Theos 链接顺序吃掉）和产物 `strip -x`（符号几乎都是导出符号，`-x` 不动），实测均无收益，已撤回无效配置。300KB 是这份功能集（完整设置界面 + 五层 hook）的合理体积，详见「已知限制」。

### v2.3.2

- **修「测速中」卡住不重置**：代理连不上时，握手探测已经返回 ❌，原代码却仍去走第二步（真实 HTTPS 取出口信息），那一步用代理字典发请求、连不上时会挂住不回调，导致状态永远停在「测速中」。现在握手失败直接收尾并显示错误；握手成功也加了 15 秒兜底，出口请求不回调时强制重置。

### v2.3.1

- **复制代理链接**：服务器分组新增一行「复制代理链接（给其他 App 用）」，把当前协议/地址/端口/账号密码拼成 `socks5://user:pass@host:port` 写进剪贴板。在另一个 App 里点「粘贴」即可原样导入，省去手抄。凭证含特殊字符时做百分号转义，粘贴端对应解码。
- **测速结果完整显示**：状态卡片原来把握手结果和出口信息压成一行、单行截断，只看到「代理可用 94 ms（SOCKS5 经…」半截。现在保留换行、行高按内容自适应，两行都完整可见。

### v2.3.0

三项体验增强：

- **代理断开 / 恢复提示**：代理连续失败触发熔断时弹一句「代理已断开」，
  探测到代理恢复时弹「代理已恢复」。用状态翻转 + 60 秒冷却去重，网络抖动不会刷屏；
  只在屏幕上 toast，不发系统通知。措辞按用户要求保持简洁正式。
- **节点预设**：设置 → 代理服务器 → 节点预设。可以把当前地址存成多个命名预设
  （家里 / 公司 / 备用），点一个立即切换，自动关 App 重开生效。只存地址、协议、凭证，
  不动用户的开关选择。同名覆盖，删除单独入口。
- **状态卡片 + 剪贴板粘贴**：开关页顶部新增状态卡片（绿色「代理已启用」/ 灰色「已关闭」+
  延迟出口摘要），点一下测速。服务器输入框右侧「粘贴」按钮识别
  `socks5://host:port`、`http://user:pass@host:port`、`host:port`，自动拆分填入。

### v2.2.5

**改配置后自动关 App，不用再手动上划杀进程。**

服务器地址 / 端口 / 凭证 / 协议 / Hook 范围 / 恢复默认这些改动，
对**已经建立的连接**无效——`NSURLSession` 在 session 建立时就把代理字典固化了，
运行期改不了；Hook 范围的 rescan 也只能加新槽位、撤不掉已绑上的。
所以这几项保存后会弹一句提示（1.6 秒，可点「取消」反悔），然后自动 `exit(0)`
退出进程，重新打开即生效。代理总开关、QUIC、视频转发、日志等级这些本来就是即时生效的，
不受影响。

### v2.2.3 / v2.2.4

内部优化，**行为不变**，让插件更省：

- **配置快照热路径零锁**：`YTPHookConfigSnapshot` 原来每条 `connect` / `sendto` /
  `getaddrinfo` 都进 mutex 复制 500 字节结构体。改成「发布序号 + 线程本地缓存」，
  配置没变时同线程直接命中 TLS，不进锁、不 memcpy；配置一改（保存设置 / 回前台）
  序号递增，各线程下次读自动刷新。
- **读日志只取尾部**：日志页原来把整份日志（上限 512KB）全读进内存再截末 64KB，
  改成 `NSFileHandle` 直接 seek 到尾部只读需要的字节，打开日志页不再白读 8 倍数据。
- **关于体积**：实测 `-Os`（无论写在 `*_CFLAGS` 还是 `OPTIMFLAGS`）都会被 Theos
  的 `tweak.mk` 固定追加的 `-O2` 覆盖，对产物无影响，已撤回。当前 dylib 约 272 KB，
  其中机器码 `__text` 仅约 105 KB，其余是 ObjC 元数据与段对齐 —— 在保留完整
  设置界面的前提下，这已是合理体积，编译器选项压不动。

### v2.2.2

- **日志页滚动不再掉帧**。原来把整份 64KB 文本塞进一个 `UITextView`，TextKit
  默认「单词换行」是惰性的：滚到 base64 地址那种几千字符无空格的长行时才做
  分词断行，算法极慢，拉几下就卡。改成 `UITableView` 一行日志一个可复用 cell，
  换行方式改 `CharWrapping`（逐字符断，无分词搜索），行高懒算一次后缓存
  （滚动时 O(1) 查表）。超长行最多显示约 5 行，**点那一行可复制全文**。

### v2.2.1

- **每次回前台无条件重建本机监听**。v2.2.0 只在 `SO_ACCEPTCONN` 判定失效时才重建，
  但内核有时会保留 LISTEN 态、accept 却已经永久阻塞 —— 这种情况 Heal 会看漏。
  现在回到前台一律拆掉旧监听、绑回原端口重建；用「世代号」让旧 accept 线程
  安静退出，避免它退出时误关掉内核复用给新 socket 的同一个 fd 号。
  已建立的 TCP 连接不受影响。
- **启动提示改成两行**：第一行「代理已连接，延迟 75ms」，第二行给具体地址。
  地址单独一行，窄屏也不会把「ms」挤成孤零零的第三行压住视频标题。
  写日志时换行会压成 ` / `，保持「一行一条」的日志格式。

### v2.2.0

这一版修两件「明明配好了，用着用着就不行」的事。

- **锁屏回来代理失效 → 修了**。根因是系统代理层的本机监听 `accept()` 只要遇到
  `errno != EINTR` 就 `break`，而锁屏 / 唤醒、Wi-Fi 重连、内存告警时内核回的正是
  `ECONNABORTED` / `EMFILE` / `ENOBUFS` 这类**临时**错误。线程一退，端口号还留着、
  系统代理还指着它，之后每条请求都是 `ECONNREFUSED` —— 只能重启 App。
  现在临时错误一律退避重试（20→200 ms），只有套接字真的没了才退出，并交给
  **看护线程每 6 秒检查、断了自动重建**（优先绑回原端口，避免 CFNetwork 缓存的
  端口失效）。视频转发的本地服务同样补上了「死 fd 空转」的判断。
- **回到前台自愈**：监听 `UIApplicationDidBecomeActiveNotification`，做四件事 ——
  重读配置、清代理 DNS 缓存（换网后代理域名可能解析到新 IP）、重置熔断、
  检查并重建监听。熔断本身也加了看护：熔断期间每 8 秒空探一次代理端口，
  通了立刻解除，不再白等 120 秒。
- **外链探针（只记日志，不代理）**：`openURL` 被调用时记一行
  `ext: openURL → host/path（系统浏览器，独立进程，不走本代理）`。
  App 里那种「唤起 Safari 打开的网页」跑在 `SafariViewService` / `mobilesafari`
  进程里，注入宿主 App 的 dylib 到不了那边 —— 这是进程边界，见「已知限制」。

### v2.1.0

- **日志分三级**：无 / 基本 / 完整。以前只有一个「详细日志」布尔开关，两头都不好用 ——
  平时嫌吵，出事又看不出东西。「基本」只写启动骨架和失败/异常，心跳、逐条转发、
  镜像扫描、自检全部归到「完整」。等级在构造函数第一行就生效，选「无」时连日志文件都不碰。
- **启动提示只说一件事**：`已连接代理：socks5://192.168.3.9:7891，延迟 25 ms`。
  延迟是当场量出来的（连代理 + 握手到中性端点，3 秒超时），填错配置时直接报
  `代理连不上：…`，不用再进设置页点测速。原来那句「会话层已启用 · 隧道层 N 处」撤掉了。
- **自动自检不再弹提示**：启动 3 秒那次端到端自检只写「完整」日志，界面上的
  「端到端自检」按钮仍然给结果。启动阶段只留一条提示。

### v2.0.0（通用版）

从「给 YouTube / X 用的专用插件」整理成「任何 App 都能用」，同时修掉几个真问题：

- **修 1.9.0 的日志 bug**：`YTPLogLine` 是 `vsnprintf` 语义，`%@` 不成立，`video:` 那批行全打成 `@ @@ · @` 并且参数错位（`HTTP 10778039456` 就是错位的长整型）。新增 `YTPLogText` / `YTPLogDebugText` 走 NSString 格式化，9 处调用改过去。
- **视频转发改流式**：以前把整条响应读进 `NSData` 再一次性写回，因此不得不设 32 MiB 上限（超了 502），首字节也要等整段下完。现在响应头一到就转发，字节边收边发，内存恒定；上游忽略 Range 时自己切窗口，不再整包缓冲。
- **媒体判定通用化**：`*.twimg.com` / googlevideo 的硬白名单换成三档（媒体后缀 → 已知 CDN → `/video/`、`mime=video` 这类路径线索）+「全量改写」兜底；同时排除本机与私有网段（10/8、172.16/12、192.168/16、169.254/16、`.local`），内网地址不会再去绕代理。
- **默认全关**：代理、QUIC、视频转发三项默认关闭，Hook 范围默认「全部镜像」。
- **详细日志开关**：关掉时只留启动、分层状态、心跳这类骨架日志；请求级明细（本地服务、转发、清单、注入、镜像扫描）只在打开时输出。日志函数每行 `fflush`，这一项对流畅度影响很直接。
- **清空日志**：诊断里一键截断，路径不变，不用去文件管理器删。
- **测速去掉 App 名字**：不再报「YouTube 501 ms / x.com 806 ms」，改成中性端点 + 出口信息（Cloudflare trace → `出口 1.2.3.4 · JP · NRT · 412 ms`）。注入到任何 App，这行结论都成立。
- **新增「启动提示」开关**：不想每次进 App 都弹通知可以关掉。
- 删掉整份 `YTPDNSRelay`（v1.7 起就 `#if 0` 停用）与三处死调用，少 700 行。

### v1.9.0

**视频转发**：视频终于走代理了。这一版只做一件事，但它是 1.7 以来所有「只有视频不行」的终点。

- 新增 `YTPMediaRelay`：`AVURLAsset` 的媒体地址改写成 `http://127.0.0.1:<端口>/v/<base64url>`，本地服务用**带代理字典的 `NSURLSession`** 取流再转发；m3u8 清单与分片一起改写，`Range` 透传并在上游忽略时自己切片。
- 设置界面「高级」新增**视频转发**开关，默认开。改写时每次都重读配置，所以**切换即时生效，不需要重启 App**。
- 去掉 1.8.2 的媒体探针（`YTPMediaProbe`）。它已经完成使命：`IOSAppProxy-19.log` 证明视频在 X 进程内用 `AVURLAsset` 加载。同时去掉了 `AVPlayerItem` / `AVPlayer` 的观测 hook —— 它们对功能没有贡献，却是「播一会儿闪退」的主要风险面。
- 本地服务守住的几件事：只改白名单媒体地址、失败回退原地址、`SO_NOSIGPIPE`（防播放器断开时被 `SIGPIPE` 打死）、并发 8 并排队、单响应 32 MiB 上限、一连接一请求。
- 心跳日志把媒体计数换成分级读数：`媒体入口 / 改写 / 收请求 / 成功 / 失败 / 清单`，并在启动 20 秒时直接给出「哪一级是 0」的结论。

### v1.8.2

只观察不改行为的一版，用来把「视频到底在哪里加载」这件事定死。

- 新增媒体探针，记录 `AVURLAsset` / `AVPlayerItem` / `AVPlayer` / `NSURLSession` 上出现的媒体地址，单进程预算 40 行。
- 结论见 `IOSAppProxy-19.log`：`media: AVURLAsset(类方法) → https://video.twimg.com/.../m3u8` 共 20 次，全在本进程 —— 改写 URL 可行。
- 同时确认「把系统代理指向自己」那条路走不通：被查询 14 次、监听端口 0 连接（`隧道累计=0`）。

### v1.5.1

只修编译，不改行为。打的是 `IOSAppProxy 1.5.1`，日志第一行会写 `==== IOSAppProxy 1.5.1 启动 ====`，方便确认跑的是不是这一版。

- **`mach_vm.h` 在 iOS SDK 里是 `#error` 桩**：Xcode 16.4 / iOS 18.5 SDK 的 `mach/mach_vm.h` 第一行就是 `#error mach_vm.h unsupported.`，只有 macOS 才有实现。改用等价的 `vm_read_overwrite` / `vm_protect`（`mach/vm_map.h`，LP64 下 `vm_address_t` / `vm_size_t` 都是 64 位，语义一致）。
- **`malloc` 的返回值要显式转换**：`Tweak.xm` 走 ObjC++ 编译，`void *` 不能隐式转成 `uintptr_t *` / `uint8_t *`，补齐两个 cast。
- **`@"..."` 和 `"..."` 不能拼接**：设置界面的日志自检串里混了 C 字符串字面量，改成全 `@"..."`。
- **`YTPLogLine` 的格式注解换成 printf 规格**：原来是 `NS_FORMAT_FUNCTION`，编译器按 NSString 规则放行 `%@`，但实现里是 `vsnprintf`，`%@` 根本不会被替换（会原样输出）。现在改成 `__attribute__((format(printf, 1, 2)))`，这类错误在编译期就暴露；唯一一处 `%@` 已改成 `%s`。
- 补 `#include <stdlib.h>` / `<sys/socket.h>`，不再靠别的头文件间接带进来。
- **CI 收集产物换成 `scripts/collect-artifacts.sh`**：原来 `find .theos -name "IOSAppProxy.dylib"` 会连 `.theos/obj/<arch>/IOSAppProxy.dylib.dSYM/Contents/Resources/DWARF/IOSAppProxy.dylib` 一起捞出来，那是个调试符号文件、不是 fat Mach-O，`lipo -thin` 直接报 `must be a fat file when the -thin option is specified`。现在 `find` 用 `-prune` 剪掉 `.dSYM` 整棵子树，并且按 `lipo -archs` 的结果决定「拆切片」还是「直接改名复制」。

### v1.5.0

- **改名 IOSAppProxy**：`TWEAK_NAME`、deb 的 `Package`/`Name`、过滤 plist、CI 产物、日志文件名全部跟着改。源码文件名保留 `YTP*`（内部符号，无影响）。
- **新增 HTTP 代理**：设置界面「代理服务器 → 协议」可选 **SOCKS5 / HTTP**。HTTP 走 `CONNECT host:port HTTP/1.1`，带 `Proxy-Authorization: Basic`，逐字节读响应头（不会把后面的 TLS 数据吃掉）。
- **修「完整版注入就闪退」**，四刀：
  1. 构造函数只写日志，装 hook 延后到主队列 —— 不在 dyld 初始化阶段碰 UIKit。
  2. hook 里只读**纯 C 配置快照**，不再在 `connect` / `sendmsg` 里读 `NSUserDefaults`（那会走 cfprefsd 的 XPC，而 XPC 自己又发包，等于在自己的钩子里再进一次网络栈）。
  3. 扫 Mach-O 全部改成 `mach_vm_read_overwrite`（内核拷副本），地址算错只会返回失败，不会 `EXC_BAD_ACCESS`。
  4. 不再用 `_dyld_register_func_for_add_image`（dyld 持锁时回调里做 `vm_protect` 不安全），改成主队列定时补扫。
- **新增「Hook 范围」**：全部镜像 / 仅主程序 / 关闭。闪退时不用换 dylib，直接收窄范围就能定位。
- **日志更抗造**：`~/Library/Caches` → `~/Documents` → `~` → tmp → `/var/mobile/Library/Caches` 依次尝试并 `mkdir -p`；全都写不进去时保留 64KB 内存缓冲，设置界面照样能看。日志文件名 `IOSAppProxy.log`。
- **设置界面自检**：「查看运行日志」顶部会打出 App / 引擎 / Hook 范围 / 协议 / 日志文件路径 / 写失败的路径，截图就能定位环境问题。
- **界面提示**：引擎是「安全模式」「未挂载」时，开关分组下面会明确写「代理不会生效」。

### v1.4.0

这一版专门修「注入后打开就闪退」，同时把排查手段做进 App 里。

- **默认不再开启代理**。之前 `enabled` 默认是 `YES`，而默认服务器是个内网 IP。注入进去第一次打开 App，所有连接都往这个不可达的地址上撞，每条卡 3~6 秒，启动阶段很容易被看门狗判超时直接杀掉（`.ips` 里是 `SIGKILL` + `0x8badf00d`），表现就是「打开就闪退」。现在默认关闭，第一次进来完全直连，要用了再自己开。
- **fail-open**：代理连不上 / SOCKS5 握手失败时，回落成直连（新建 socket 再 `dup2` 覆盖），不会再把 App 的网络打死。超时也从 6 秒收到 3 秒。
- **去掉 facebook fishhook**。iOS 15+ 的 App 用 chained fixups 链接，`__la_symbol_ptr` 的间接符号表已经不存在，老 fishhook 在那里按索引读 `nlist` 会越界，在启动阶段就是 `EXC_BAD_ACCESS`。现在改成扫 `__got` / `__auth_got` 槽位：dyld 解析完以后槽位里就是真实函数地址，值等于 `dlsym("connect")` 的就换成我们的实现。不解析间接符号表，最坏情况只是「没换上」，不会踩坏内存。
- **构造函数不再碰 UIKit**：手势注册挪到主队列回调里，dylib 加载阶段只读配置、装 hook。
- **加了启动检查点日志**：`<App 沙盒>/Library/Caches/ytproxy.log`，构造函数每一步都落盘；设置界面「诊断」加了「查看运行日志」，可以一键复制。
- **CI 多出一个安全模式产物** `YTProxy-safe-arm64.dylib`：完全不 hook，用来二分定位「到底是我代码的问题还是注入的问题」。

### v1.3.0

- **修掉 Actions 编译失败**：`Tweak.xm:7:9: fatal error: 'fishhook.h' file not found`。原因是源码里有 `#import "fishhook.h"`，但 `fishhook.c` / `fishhook.h` 从来没提交进仓库（README 里写了、仓库里没有）。现在把 Facebook 的 fishhook 源码放进 `fishhook/`，`Makefile` 里加 `-Ifishhook` 并把它列入编译源文件，CI 不需要联网拉依赖。
- **顺手修掉一个秒退隐患**：原 `Makefile` 里有 `YTProxy_LIBRARIES = substrate`，会给 dylib 写一条 `libsubstrate.dylib` 的加载依赖，跟「运行时 dlopen 探测、不硬依赖」的设计自相矛盾；注入器只搬 dylib 时就会 `Library not loaded` 秒退。已删除，并在 CI 里加了 `otool -L` 检查，依赖里一旦出现 substrate/ellekit 直接让构建失败。
- **新增设置界面**：双指长按呼出，含代理开关、服务器/端口/账号密码、QUIC 阻断、连通性测试、恢复默认。
- **去掉 `%hook`**：手势改用系统手势识别器，不再需要 `MSHookMessageEx`；代码拆成 `Tweak.xm` + 4 个模块。
