# 云端构建（GCE）

在Google Cloud上为gaokun3构建crDroid：每次构建临时创建一台`c3d-standard-60-lssd`实例（60核，默认Spot），从干净的源码树构建，产物上传至Cloudflare R2，结束后实例自行删除。目前仅用于我们自己的测试构建，不用于发版。

> 状态（2026-11-24）：首次完整构建已成功（`gk3b-261123-2019-62862ac`，共178分钟），产物尚未上机测试。

## 组成

| 文件 | 运行位置 | 作用 |
|---|---|---|
| `gk3cloud` | 本机WSL | 入口：初始化项目、上传预置文件、保存R2凭据、启动构建、查看日志、下载产物 |
| `config.sh` | 本机WSL | 区域、机型、桶名等设置，均可由环境变量覆盖 |
| `vm/build.sh` | 构建实例 | 构建流程本身，由cloud-init以`gk3-build`服务启动 |
| `vm/build-kernel.sh` | 构建实例 | 按输入包中的配方编译内核与DTB |
| `vm/check-set.sh` | 构建实例 | 预置文件检查，复制自`experiments/prebuilts-20261124/check-set.sh` |
| `vm/presign.py` | 构建实例 | 为R2中的产物生成7天有效的下载链接 |
| `vm/shutdown.sh` | 构建实例 | Spot实例被回收时保存日志 |

## 存储

| 位置 | 内容 | 保留 |
|---|---|---|
| `gs://<项目>-gk3-inputs` | 预置文件包（`prebuilts/<名称>.tar.zst`，含内核配方`kernel/`），`prebuilts/CURRENT`记录当前使用的包 | 长期 |
| `gs://<项目>-gk3-cache` | `.repo`缓存（`repo/<组>/shard-NN.tar.zst`共8个分片，`repo/CURRENT`指向当前的一组）；ccache（`ccache/ccache.tar`，上限20 GB）；每次构建的源码包（`src/<提交>.bundle`） | 缓存长期，源码包30天 |
| `gs://<项目>-gk3-logs` | 每次构建一个目录（以实例名命名）：`build.log`、`result.json`、`error.log`、`soong.log`、`ninja_log.zst`（ninja每一步的起止时间）、`kernel-logs.tar.zst`（内核构建的日志与最终`.config`），失败时另有`m.log.zst`与`repo-sync.log.zst` | 30天 |
| R2私有桶 | 产物（`builds/<构建戳>-<提交>/`） | 建议在R2控制台设置14天的生命周期规则 |

缓存桶已关闭软删除（由`setup`设置；在加入这项设置之前建立的项目，须重新运行一次`setup`）：每次构建都会覆盖缓存，若开启软删除，被替换的旧缓存会继续计费7天。上传失败时可能留下`ccache/ccache.tar.part`，由生命周期规则在1天后删除。

GCS与构建实例同在us-east1，彼此之间的传输不收费。实例使用Standard网络层级，每月前200 GiB出站流量免费，产物上传至R2不产生流量费用；R2下载不收费。产物中含有华为固件等专有文件，R2桶须保持私有。

## 一次性准备

1. 在WSL中安装Google Cloud CLI，执行`gcloud auth login`和`gcloud config set project <项目ID>`。
2. 将结算账号升级为付费账号。免费试用账号最多只能同时运行8个vCPU，且无法申请提高配额。
3. 在配额页面确认us-east1的C3D CPU与Spot（Preemptible）CPU配额各不少于60个、Spot本地SSD配额不少于1500 GB（该机型带4块375 GB本地SSD）。默认配额（64个CPU、1500 GB）恰好够一台实例使用，因此同一时间只能运行一个构建；需要同时运行时须申请提高配额，或用`GK3C_MACHINE=c3d-standard-30-lssd`改用30核机型。
4. 在Cloudflare开通R2，新建一个私有桶，并创建仅限该桶读写的R2 API令牌（S3兼容的访问密钥）。若桶设置了辖区（如美国），S3终结点须使用该辖区的地址，例如`https://<账户ID>.us.r2.cloudflarestorage.com`；使用默认终结点访问时，R2会返回`AccessDenied`。
5. 执行：

```sh
cloud/gk3cloud setup          # 启用API，创建服务账号、自删除角色和三个GCS桶
cloud/gk3cloud inputs build/prebuilts-20261125   # 上传预置文件包，并设为当前使用的包
cloud/gk3cloud secret         # 输入R2的端点、桶名和访问密钥，经实际读写测试后保存至Secret Manager
```

`secret`会显示两个密钥的长度和访问密钥ID的末4位，然后用这组凭据在桶中上传一个测试文件、通过预签名链接下载比对，再将其删除；任何一步失败都不会保存。本机无法连接R2时，可改用`secret --no-test`跳过测试。

构建实例使用的服务账号`gk3-builder`只能读取预置文件、读写缓存与日志桶、读取R2凭据，并删除实例；它无法创建实例。

## 构建与测试

```sh
git -C gaokun-android fetch upstream
cloud/gk3cloud build                      # 构建upstream/dev，Spot
cloud/gk3cloud build --ref <分支或提交>    # 本地未推送的分支同样可以构建
cloud/gk3cloud log <实例名> -f             # 跟踪日志，直至构建结束
cloud/gk3cloud fetch <实例名>              # 下载产物至build/cloud/<实例名>/并校验sha256
```

常用选项：`--on-demand`（改用按需实例）、`--keep-on-fail`（构建失败时保留实例以便排查，6小时上限仍然生效）、`--with-super`（同时上传`super.img.zst`）、`--no-ccache`（不使用ccache，GCS中的缓存保持不变）、`--prebuilt-kernel`（不编译内核，改用预置文件包中的`prebuilt-boot/`，例如测试另一版内核时）、`--version`（设置`GK3_VERSION`）。

ccache疑似损坏时，可删除`gs://<项目>-gk3-cache/ccache/ccache.tar`，下次构建将从空缓存开始。

下载的OTA包可使用`gaokun-android/scripts/install-ota-local.sh`安装。安装前须通过`tabletq`取得平板，并确认平板旁边有人可以按电源键。

## 内核

ROM中的内核与DTB由构建实例从同一个gaokun-android提交编译，所以dev合并了内核或设备树的改动后，直接构建即可，不需要另行准备内核。编译方法与`docs/BUILDING.zh-CN.md`相同，所需的输入在预置文件包的`kernel/`中：

- `recipe.env`：主线stable的地址、标签与提交，buildbot层打完后应得的树哈希，kernel.org交叉编译器的地址与sha256；
- `base-patches/`：linux-gaokun-buildbot的19个提交（`git am`）；
- `config-base.gz`：配置起点，即平板上开发构建20261122的`/proc/config.gz`。

编译时依次核对编译器的sha256、v7.2.9的提交与buildbot层的树哈希，再打上本仓的补丁与ReSukiSU，以`config-base.gz`为起点关闭`GCC_PLUGINS`并运行`kernel-config-android.sh`（其断言必须全部通过）。最终配置与`config-base.gz`的差异（编译器相关的符号除外）打印在日志中，`result.json`记录差异的行数；差异通常只来自`kernel-config-android.sh`此后新增的设置。补丁需要模糊匹配（fuzz）才能打上时，日志中会给出警告并列出这些补丁，`result.json`记录其数量。

注意：配置以快照为起点，`kernel-config-android.sh`此后删除的设置不会因此撤销，差异中也看不到。

上游构建机的配置或buildbot层变化时，须更新`kernel/`并上传新的预置文件包。

## 构建流程

`vm/build.sh`依次执行以下阶段，各阶段耗时记录在`result.json`中：

1. `packages`：安装构建依赖、`repo`与ccache。
2. `disks`：将本地SSD组成RAID0，挂载于`/build`。
3. `gaokun-android`：从源码包检出指定提交。
4. `inputs`：取回预置文件包并校验sha256。包中有内核配方且未使用`--prebuilt-kernel`时，随即在后台编译内核与DTB（`build-kernel.sh`），与后面的阶段同时进行。
5. `repo-restore` / `repo-sync`：并行取回`.repo`缓存的8个分片（每个分片各自下载、解压、解包，超时或失败时重试一次，日志中记录各分片的用时），再执行`repo sync`。缓存不存在、取回失败、超过7天或仍是旧的单个对象（`repo/dot-repo.tar.zst`）时，在构建期间以最低的CPU与I/O优先级上传新的一组分片；全部上传完成后才更新`CURRENT`。被替换的那组与最新的3组始终保留（其他实例此时可能正在取回它们），其余超过7小时的分片组随即删除；单个对象在分片已有过一次刷新后删除。
6. `tree`：复制设备树、预置文件和`tools/gk3boot/core`（复制为设备树内的`gk3core/`，供`boot_control`链接`libgk3core`），运行`crdroid-tree-fixes.py`、`setup-libcamera-tree.sh`和Mesa的`regen.sh`。
7. `kernel`：等待内核编译完成（失败时整个构建失败，不会退回预置的内核），以编出的`vmlinuz.efi`与DTB替换`prebuilt-boot/`中的文件，然后运行`check-set.sh`。
8. `ccache-restore`：等待ccache取回完成。取回在`disks`之后即在后台开始，与前面的阶段同时进行；缓存不存在或取回失败时从空缓存开始。
9. `build`：`lunch lineage_gaokun3-cp2a-userdebug`后，在同一次调用中执行`m bacon superimage`。ccache的缓存目录为`/build/ccache`，上限20 GB（一次完整构建约10 GB），与crDroid的默认设置一样不启用direct mode：direct mode只核对上次编译时实际用到的头文件，发现不了此后新增的头文件，也发现不了只被`__has_include`检测的头文件被删除，可能沿用过期的编译结果。编译结束后，命中率与缓存大小记录在`result.json`中；只要本次新增了缓存条目（构建失败时也是如此），即在后台将缓存上传至临时对象，完成后再替换正式对象，上传失败或超时（1小时）时旧缓存保持不变。
10. `collect` / `upload`：收集OTA包、`boot.img`、`gaokun3.json`、`build.prop`与仓库清单，上传至R2并生成下载链接。

实例先上报结果，再等待缓存上传结束，然后删除自身。`gk3cloud log -f`会一直跟踪到实例删除，以便看到缓存上传的结果；在此之前启动的下一次构建取回的是旧缓存。

启动实例之前，`gk3cloud build`会先在本机检查设备树中的XML文件能否解析，与`sync-device-tree.sh`第0步相同。实例名的格式为`gk3b-<年月日>-<时分>-<提交>`（UTC）。

无论成功或失败，实例都会先上传日志和`result.json`，再删除自身。Spot实例被回收时，`result.json`的状态为`preempted`，重新执行`build`即可。若自行删除失败，实例会关机：关机后不再产生计算费用，但实例与50 GB启动盘会一直保留，6小时上限也不再生效。此时`gk3cloud status`会列出该实例，请用`gk3cloud kill <实例名>`删除。

## 费用（估算）

实测耗时（2026-11-24，Spot，当时`.repo`缓存尚未分片）：

| | 30核，ccache为空 | 30核，ccache已有缓存 | 60核，ccache已有缓存 |
|---|---|---|---|
| 准备阶段（`.repo`恢复、`repo sync`等） | 约13分钟 | 约15分钟 | 约13分钟 |
| `m bacon superimage` | 158分钟 | 86分钟 | 48分钟 |
| 共计 | 171分钟 | 102分钟 | 60分钟 |

无`.repo`缓存时`repo sync`约18分钟。编译期间CPU始终满载；有缓存时，C/C++编译的CPU时间从59降到20核·小时，余下的主要是预处理与Java/Kotlin。60核时`m`的前约4分钟为Soong/Kati分析，仅用到少数核心；此后ninja直到结束前约3分钟一直满载，最后几分钟由SystemUI的编译链（Kotlin编译与R8）、API检查与OTA打包决定。内核在准备阶段于后台编译完成，不延长构建时间。60核的冷构建预计约100分钟（尚未实测）。

| 项目 | 费用 |
|---|---|
| 实例（`c3d-standard-60-lssd`） | Spot每小时约0.72美元，按需约2.89美元 |
| 单次构建 | Spot：有缓存约0.75美元（实测），冷构建约1.2美元（估算） |
| GCS存储（`.repo`缓存约100 GB，ccache不超过20 GB） | 每月约3–4美元 |
| 出站流量 | 每月200 GiB以内免费 |
| R2 | 每月10 GB以内免费 |
