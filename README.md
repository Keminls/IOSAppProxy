# AppProxy（原 YTProxy）— 给任意 App 单独挂 SOCKS5

一个通用 dylib：**注入到哪个 App，就只接管那个 App 的 TCP 出站连接**，其余 App 完全不受影响（它们身上没有这个库）。默认值 `192.168.3.9:7891`，装完即生效；服务器、端口、账号密码可在 App 内随时改。

关键点：**配置是每个 App 各存一份**的。因为偏好写在各 App 自己的沙盒里，所以同一个 dylib 注入到 YouTube 和 X，可以给它们配不同的代理服务器，互不干扰。

## 文件说明

| 文件 | 作用 |
|---|---|
| `Tweak.xm` | 全部逻辑：配置读写、SOCKS5 握手、connect/getaddrinfo 挂钩、三指双击面板 |
| `fishhook.c` / `fishhook.h` | Facebook 的符号重绑定库（BSD），没有 substrate/ElleKit 时的兜底方案 |
| `YTProxy.plist` | MobileSubstrate 的注入过滤。`make package` 打 deb 时**必须**有它，否则 staging 阶段直接报 `missing a filter property list` |
| `Makefile` | Theos 构建脚本，arm64 + arm64e，iOS 14+ |
| `control` | deb 元信息 |
| `.github/workflows/build.yml` | 没有 Mac 就用 GitHub Actions 云端编译 |

> 关于 `YTProxy.plist`：它**只影响 deb 的注入范围**，不影响 dylib。TrollFools / LCSign / 轻松签这类注入方式直接往 App 的 Mach-O 里写 `LC_LOAD_DYLIB`，根本不读 Filter——注入谁就只在谁里面加载。但 Theos 在 `make package` 时强制要求存在这个文件，所以必须留着。
>
> 默认只写了 `com.google.ios.youtube`。想换成别的 App，改里面的 bundle id；留空数组 `() ` 等于全机接管所有 App 的 TCP，别那么干。

## 怎么打包出 dylib

### 方式一：GitHub Actions（没有 Mac 就走这条）

1. 新建一个 GitHub 仓库，把本目录**全部内容**推上去（含 `.github/workflows/build.yml`）；
2. 仓库页 → **Actions** → 左侧选 `Build` → 右上 **Run workflow**；
3. 大约 3 分钟后，进这次 run 的页面，底部 **Artifacts** 下载 `dylib`；
4. 解压得到两个文件：
   - `YTProxy.dylib` ← 直接拿去注入
   - `*.deb` ← 越狱用（rootless）

Actions 里跑的实际命令是：

```bash
make clean package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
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

- deb：`packages/com.keminl.ytproxy_1.1.0_iphoneos-arm.deb`
- **dylib**：`.theos/obj/iphoneos.arm64/YTProxy.dylib`（arm64e 在 `.theos/obj/iphoneos.arm64e/`）
- 想快速找：`find .theos/obj -name "*.dylib"`

只想出 dylib、不要 deb：`make`（不带 package）。

### 方式三：只要 dylib，不要 Theos

理论上可以用 Xcode 建一个 iOS Dynamic Library target，把 `Tweak.xm` 里的 `%hook` / `%ctor` 换成手写 `__attribute__((constructor))` 和 `MSHookFunction` 调用，链接 `libsubstrate`。不推荐——Logos 的 `%hook` 省掉的样板代码比你想的多。老实走前两条。

## 安装 / 注入

**TrollFools（TrollStore，不越狱）**
打开 TrollFools → 找到目标 App → 添加 → 选 `YTProxy.dylib` → 注入。App 右侧计数 +1 即成功。想再挂第二个 App，重复一遍即可。

**越狱**
Sileo 装 deb（注意：deb 方式需要 Filter，见下），或手动把 dylib 丢进
`/var/jb/Library/MobileSubstrate/DynamicLibraries/`（rootless）/
`/Library/MobileSubstrate/DynamicLibraries/`（rootful），然后 `ldrestart`。

**deb 方式的注入范围**
改 `YTProxy.plist` 里的 bundle id 数组即可（一个 App 写一个，可写多个）：

```xml
{ Filter = { Bundles = ( "com.google.ios.youtube", "com.tencent.xin" ); }; }
```

写成空数组 `()` 就是全机生效（所有 App 的 TCP 都走代理），那不是你要的效果。

## 使用

目标 App 里 **三指双击屏幕** 呼出面板：

- 顶部会显示当前 App 的 bundle id，方便确认自己在改哪一份配置；
- 四个输入框：服务器 IP / 端口 / 用户名 / 密码，改完点「保存并启用」；
- 「关闭代理」把开关关掉，重启 App 后完全直连；
- 保存时底部 toast 回显生效地址。

配置落在各自 App 容器里的 `Library/Preferences/com.ytproxy.prefs.plist`。另外 `Tweak.xm` 顶部定义了全局默认值路径：

```objc
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.ytproxy.plist";
```

**注意优先级**：App 沙盒里有配置就用沙盒的，没有才读这个全局文件。所以想给所有 App 一个统一默认值，就放一个全局 plist；某个 App 一旦在面板里保存过，就用自己的那份，不会互相覆盖。

## 改名

想把 `YTProxy` 改成别的名字，改三处即可：`Makefile` 里的 `TWEAK_NAME`、`control` 里的 `Package`、以及 dylib 文件名。`Tweak.xm` 里的类名（`YTProxyConfig`）改不改都行，纯内部符号。

## 实现要点

1. **`connect()` 重定向**：拿到目标 `sockaddr_in` 后改写成代理地址，连上后在同一 fd 上完成 SOCKS5 握手，成功即向调用方返回 0。调用方以为连的是原服务器，实际是隧道。
2. **`getaddrinfo()` 记域名**：维护 IP→域名表，`connect` 时反查，命中就发 `ATYP=0x03` 域名请求，交给代理解析，避免本地 DNS 泄露。
3. **拒掉 QUIC**：YouTube、部分 Google 系 App 默认走 HTTP/3（UDP 443）。`sendto` / `sendmsg` / `connect` 上对 UDP:443 返回 `ECONNREFUSED`，客户端探测失败后回落 TCP。不想拦就把 `blockQUIC` 改成 NO（但 UDP 会直连泄露）。
4. **绕过清单**：127/8、10/8、172.16/12、192.168/16、169.254/16、100.64/10、组播，以及代理服务器自身，全部直连，避免环路、避免把内网流量也塞进代理。
5. **非阻塞 socket**：握手期间临时清 `O_NONBLOCK` 并设 6 秒收发超时，完成后恢复原标志，尽量不干扰上层 select/poll。
6. **上下文隔离**：所有状态都是进程内的，不写系统级配置、不装 VPN、不建 utun，所以 App 的 VPN 检测（看接口列表）看不到任何东西。

## 已知限制

- **IPv6 不代理**：目标为 `AF_INET6` 时直接放行。有原生 IPv6 的网络可能被绕过。要堵死就在 `ytp_connect` 里对 v6 返回 `ENETUNREACH` 逼它回落 v4，或路由器关 v6。
- **同步握手**：占用发起连接的线程，代理不通最多卡 6 秒。局域网代理一般 10ms 内完成，跨公网建议把 `tv_sec` 调小到 2~3。
- **只管 TCP**：原生 UDP 业务（游戏、BT）不代理。
- **不再依赖 Substrate/ElleKit 加载**：v1.2.0 起不链接 `libsubstrate`，改为运行时 `dlopen` 探测 ElleKit / Substrate / libhooker。找不到 hook 引擎时只打日志、不接管网络，**不会再闪退**。这也顺带解决了「注入器只搬 dylib 不搬依赖 → dyld 找不到 libsubstrate → App 秒退」这个最常见的坑。
- **密码明文**：prefs plist 里是明文，别截图外发。

## 兼容性

| 环境 | 能不能用 | 走哪条路 |
|---|---|---|
| 越狱设备（Dopamine / palera1n 等） | ✅ 完整功能 | ElleKit 提供 `MSHookFunction`，inline hook 全覆盖，手势面板可用 |
| TrollStore + TrollFools（iOS ≤ 17.0） | ⚠️ 能用，功能打折 | 没有 hook 引擎，自动退回 fishhook 符号重绑定；只能覆盖 import 了 `connect` 的镜像，手势面板不可用 |
| 自签重打包（Sideloadly / Esign） | ⚠️ 同上 | 注入后重签 IPA，fishhook 路线 |
| iOS 18 及以上 | ❌ TrollStore 不可用 | 官方注入链路已经没了，只能自签重打包，或等越狱 |

**关于 iPhone 17 / iOS 27**：TrollStore 的上限是 iOS 17.0，iOS 27 上没有任何注入器可用。要在新机上跑，唯一现实路径是把 dylib 注入到一个已解密的 YouTube IPA 里，再用自己的证书重签安装（Esign / Sideloadly）。本工程编译时已经保留 **arm64e** 切片，`minos` 是 14.0，所以二进制本身在 iOS 27 / A19 上能加载；能不能真的接管流量，取决于那时 YouTube 是否还通过 `connect()` 出网。

## 注入后闪退怎么查

先看崩溃日志：设置 → 隐私与安全性 → 分析与改进 → 分析数据 → 找 App 名的 `.ips`，看头两行。

| 日志特征 | 原因 | 处理 |
|---|---|---|
| `Library not loaded: /var/jb/usr/lib/libsubstrate.dylib` | dylib 硬链接了 substrate，注入器没搬依赖 | v1.2.0 已修（改为运行时 dlsym） |
| `EXC_BAD_ACCESS` 在 `dyld` / `_dyld_start` | 依赖或签名问题 | 用 TrollFools 重新注入，让它自己重签 |
| `Code Signature Invalid` | 签名被破坏 | 同上；不要手动塞文件 |
| 崩溃栈在 `ytp_*` 函数里 | 钩子逻辑问题 | 把栈贴出来 |

如果 v1.2.0 仍然秒退，且日志里没有 `[YTProxy]` 字样，说明连构造函数都没跑到，问题在加载层（依赖/签名/架构），与代理逻辑无关。


## 调试

```bash
log stream --predicate 'eventMessage CONTAINS "YTProxy"' --level debug
```

正常应看到：`[YTProxy] loaded -> 192.168.3.9:7891 enabled=1 blockQUIC=1 gesture=1`。

如果看到 `没有可用的 hook 引擎`，说明设备上既没有 ElleKit 也没有 Substrate——纯 TrollStore 裸机就是这种情况，需要在 TrollFools 注入时一并注入 `libellekit.dylib`，或先装好 ElleKit。

连不上按这个顺序查：手机能否直连代理（`nc -vz 192.168.3.9 7891`）→ 代理是否允许局域网接入（Clash 系注意"允许局域网连接"开关）→ 是否只监听 127.0.0.1 → 改完配置有没有杀掉 App 重开（已建立的连接不会迁移）。
