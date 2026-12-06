# crDroid测试构建

本仓库存放[gaokun-android](https://github.com/gaokun3-dev/gaokun-android)（华为MateBook E Go上的crDroid）的测试构建，以及生成这些构建的流水线。测试构建由维护者手动发起，在Google Cloud的临时构建实例上从干净的源码树编译，产物发布在本仓库的[Releases](https://github.com/gaokun3-dev/crdroid-test-builds/releases)页，用于在正式版本发布之前测试已合入`dev`的改动。

## 下载与安装

每个测试构建是Releases页中的一个版本，名称为`<提交>@<分支>`，标签与构建实例同名（`gk3b-<年月日>-<时分>-<提交>`，UTC）。说明中列出构建所用的gaokun-android提交、分支与安全补丁级别。附件中包括完整的构建日志`build.log`，各文件的SHA256见`SHA256SUMS`。

- `crDroidAndroid-*.zip`：OTA包。在"设置 → 系统 → 系统更新"中使用"安装本地更新"即可安装，参见gaokun-android安装说明的[系统更新](https://github.com/gaokun3-dev/gaokun-android/blob/dev/docs/INSTALL.zh-CN.md#系统更新)一节。
- `boot.img`、`gaokun3.json`、`system-build.prop`、`vendor-build.prop`、`crdroid-manifest.xml`（crDroid各项目的确切版本）、`SHA256SUMS`。

注意事项：

- 测试构建尚未经过上机测试，可能存在正式版本中没有的问题。安装前请备份重要数据。
- 测试构建与正式版本使用相同的签名，可以直接覆盖安装在正式版本之上。但测试构建始终基于最新的crDroid，安全补丁级别可能高于当前的正式版本。**安装测试构建后，请勿再安装安全补丁级别更早的版本**（包括较早的正式版本），否则系统会因降级而无法正常使用。各构建的安全补丁级别写在其说明中。
- OTA包中包含华为固件与Google应用等专有文件，仅供在自己的设备上安装使用。

## 发起构建

在本仓库的Actions页选择"Build"，点击"Run workflow"：

| 输入 | 说明 |
|---|---|
| `branch` | 要构建的gaokun-android分支，默认为`dev`；构建的是运行开始时该分支的最新提交 |
| `options` | 构建选项，见下文 |

同一时间只运行一个构建。已有构建在运行时，新发起的构建会排队等待；排队中的构建只保留最新的一个，更早排队的会被取消。

只能构建已推送到gaokun-android的分支，尚未推送的提交需要先推送到一个分支。每个构建都会发布，名称中的提交与分支都可以在gaokun-android中查到；`dev`的构建标记为最新版本（Latest）。Actions的运行日志是公开的。

构建选项：`--no-ccache`（不使用ccache，GCS中的缓存保持不变）、`--prebuilt-kernel`（不编译内核，改用预置文件包中的`prebuilt-boot/`）、`--prebuilt-gk3boot`（不编译统一启动入口，改用预置文件包中的`prebuilt-gk3boot/`；钉住gk3boot release的提交忽略此选项）、`--on-demand`（改用按需实例）、`--keep-on-fail`（构建失败时保留实例以便排查，6小时上限仍然生效）、`--version STR`（设置`GK3_VERSION`）、`--inputs NAME`（指定预置文件包）、`--zone ZONE`（只尝试该可用区）。

也可以用`gh`从命令行发起，效果与在网页上发起相同：

```sh
gh workflow run build.yml -R gaokun3-dev/crdroid-test-builds -f branch=<分支> [-f options='<构建选项>']
```

维护者可以在本机用`gk3cloud`查看与管理构建，需要已登录的`gcloud`与`gh`：

```sh
./gk3cloud status                     # 构建实例与最近几次构建的结果
./gk3cloud log <实例名> -f             # 跟踪日志，直至构建结束
./gk3cloud fetch <实例名> [目录]       # 下载该构建的Release附件，按其SHA256SUMS校验（草稿也可以）；默认目录为./<实例名>
./gk3cloud kill <实例名>               # 删除构建实例
```

## 工作原理

```
GitHub Actions（手动发起，指定gaokun-android的分支）
  ├─ 取得该分支当前的最新提交，以下两个job都构建这个提交
  ├─ 经Workload Identity Federation登录Google Cloud（不保存任何长期密钥）
  ├─ 创建草稿Release
  ├─ 启动构建实例，交给它本次运行的GITHUB_TOKEN（对本仓库有写权限，运行结束即失效）
  ├─ 跟踪构建日志，约1小时
  └─ 核对产物，写入说明，发布Release；构建失败或运行被取消时，删除构建实例与草稿

GitHub Actions的arm64运行器（同一次运行中的另一个job，与上面同时进行）
  └─ 从同一提交编译统一启动入口，放入缓存桶，供构建实例取用

构建实例（GCE，c3d-standard-60-lssd，Spot）
  ├─ 从私有GCS桶取回预置文件包、.repo缓存与ccache
  ├─ repo sync，按gaokun-android的构建说明准备源码树，编译内核与ROM
  ├─ 将产物直接上传至草稿Release
  └─ 上报结果，删除自身
```

构建实例由`vm/build.sh`驱动，依次执行以下阶段，各阶段耗时记录在`result.json`中：

1. `packages`：安装构建依赖、`repo`与ccache。
2. `disks`：将本地SSD组成RAID0，挂载于`/build`。
3. `gaokun-android`：从源码包检出指定提交。
4. `inputs`：取回预置文件包并校验SHA256。包中有内核配方且未使用`--prebuilt-kernel`时，随即在后台编译内核与DTB（`vm/build-kernel.sh`），与后面的阶段同时进行。
5. `repo-restore` / `repo-sync`：并行取回`.repo`缓存的8个分片，再执行`repo sync`。缓存不存在、取回失败或超过7天时，在构建期间以最低优先级上传新的一组分片，全部上传完成后才切换。
6. `tree`：local manifest中有设备仓库（`device/huawei/gaokun3`）的提交，设备树由`repo sync`取得：`proprietary-files.txt`尚未列出人脸模型的提交先从预置文件包放入人脸模型，然后运行准备脚本`scripts/prepare-tree.sh`（local manifest钉住gaokun3-dev/crdroid-patches的提交运行源码树中`vendor/gaokun3-patches`的那一份，更早的提交运行gaokun-android中的；核对钉住的项目，下载gk3boot、fcitx5、CatShare（设备树带有`prebuilt-apps/catshare/`且钉住的crdroid-patches带有`fetch-catshare.py`时；设备树带有该目录而crdroid-patches没有该脚本时，`check-set.sh`报告缺少CatShare）与降噪服务所需的文件，再应用补丁；local manifest尚未钉住gaokun3-dev/mesa的提交另由它重新生成Mesa，尚未钉住gaokun3-dev/libcamera的提交另由它准备libcamera），之后放入预置文件包中的`prebuilt-boot/`，其中的内核由`kernel`阶段替换。更早的提交从gaokun-android复制设备树与预置文件（早于gk3boot仓库的提交另复制`tools/gk3boot/core`；设备树有`prebuilt-apps/catshare/CatShare.apk.url`时，按它下载CatShare并以`.sha256`校验），运行`crdroid-tree-fixes.py`、`setup-libcamera-tree.sh`和Mesa的`regen.sh`。
7. `kernel`：等待内核编译完成（失败时整个构建失败，不会退回预置的内核），替换`prebuilt-boot/`中的内核与DTB。
8. `gk3boot`：设备树中有`prebuilt-gk3boot/gk3boot.lock`时（设备仓库总是有），按它从gk3boot仓库的release下载统一启动入口；早于gk3boot仓库、有`scripts/gk3boot/build-prebuilt.sh`且未使用`--prebuilt-gk3boot`的提交，等待arm64 job编译的统一启动入口（失败或40分钟内未完成时整个构建失败），校验其提交后替换`prebuilt-gk3boot/`中的三个文件。然后运行`vm/check-set.sh`检查预置文件；源码树中有vendor仓库时，专有文件在vendor仓库中检查。
9. `ccache-restore`：等待ccache取回完成。
10. `build`：`lunch lineage_gaokun3-cp2a-userdebug`后，在同一次调用中执行`m bacon superimage`。ccache上限20 GB，与crDroid的默认设置一样不启用direct mode，以免沿用过期的编译结果。本次新增了缓存条目时，在后台上传新的缓存。
11. `collect` / `upload`：收集OTA包、`boot.img`、`gaokun3.json`、`build.prop`与仓库清单，上传至草稿Release（`vm/gh-upload.py`）。

Spot实例被回收时，`result.json`的状态为`preempted`，重新发起构建即可。实例自行删除失败时会关机，此时`gk3cloud status`会列出该实例，请用`gk3cloud kill`删除。

### 内核

ROM中的内核与DTB由构建实例从同一个gaokun-android提交编译，方法与gaokun-android的`docs/BUILDING.zh-CN.md`相同。交叉编译器的地址和校验值来自预置文件包的`kernel/recipe.env`。具体流程取决于该提交：

- 含`scripts/kernel-prepare.sh`的提交（Linux 7.4起）：由该脚本按`scripts/kernel-source.conf`取得gaokun3-dev/linux的标签与对应的gaokun3-dev/linux-patches提交，接入BakaSU，并从`gaokun3_defconfig`起运行linux-patches中的配置脚本（其断言必须全部通过）。7.4的binder只有Rust实现，因此构建实例另行安装固定版本的Rust与bindgen（版本见`vm/build-kernel.sh`）。
- 此前的提交：`recipe.env`中另有主线stable的地址和校验值，`kernel/`中另有linux-gaokun-buildbot的补丁（`base-patches/`）与配置起点`config-base.gz`。编译时依次核对编译器、主线提交与buildbot层的树哈希，再打上gaokun-android的补丁与ReSukiSU，以`config-base.gz`为起点运行`kernel-config-android.sh`（其断言必须全部通过）。最终配置与起点的差异打印在日志中；需要模糊匹配才能应用的补丁会给出警告。

### 统一启动入口

gk3boot拆分为独立仓库（[gaokun3-dev/gk3boot](https://github.com/gaokun3-dev/gk3boot)）后，gaokun-android的提交在`device/huawei/gaokun3/prebuilt-gk3boot/gk3boot.lock`中钉住gk3boot的一个release：构建实例在`gk3boot`阶段用`scripts/fetch-gk3boot.py`（与准备脚本取自同一处）下载`gk3boot.efi`、`fastboot.img`并校验sha256与提交，`libgk3core`由local manifest中的`bootable/gk3boot`提供；arm64 job对这些提交不做任何事。

早于gk3boot仓库的提交，`prebuilt-gk3boot/`中的`gk3boot.efi`、`fastboot.img`与`version`从同一提交编译，但不在构建实例上进行：构建镜像是arm64的，在x86_64的构建实例上只能模拟运行，要多花十几分钟。workflow中另有一个job在GitHub的arm64运行器（`ubuntu-24.04-arm`，公开仓库免费）上运行`gk3cloud ci-gk3boot`，与构建实例的前几个阶段同时进行：

- 运行gaokun-android的`scripts/gk3boot/build-prebuilt.sh`，先跑主机单测，再在arm64容器里编出两份产物；
- 产物连同提交与构建日志打包为`gs://<项目>-gk3-cache/gk3boot/<提交>/gk3boot.tar`，构建实例在`gk3boot`阶段取用；
- 同一提交已有这个文件时直接沿用，不再编译；编译失败时改为留下`failed-<运行ID>-<尝试次数>.log`，构建实例据此停止构建，并在日志中列出它的末尾；
- 脚本自身的输出只进入这两个文件，不出现在公开的运行日志中。

这些提交的版本串按进入产物的源码最近一次改动所在的提交生成。早于该脚本的提交，以及使用`--prebuilt-gk3boot`时，改用预置文件包中的版本。

## 私有输入与存储

不能公开分发的构建输入打包为预置文件包，存放在私有GCS桶中，不在本仓库里，只有构建实例的服务账号能读取。设备树由设备仓库提供的提交只从中取内核配方与`prebuilt-boot/`（未使用`--prebuilt-kernel`时其中的内核由`kernel`阶段替换），人脸模型尚未放入vendor仓库的提交另取人脸模型；更早的提交还从中取华为固件、传感器DSP文件、音效与麦克风阵列系数、降噪运行库与指纹TA，其中使用vendor仓库的提交构建时改用vendor仓库中的专有文件。

| 位置 | 内容 | 保留 |
|---|---|---|
| `gs://<项目>-gk3-inputs` | 预置文件包（`prebuilts/<名称>.tar.zst`，含内核配方`kernel/`），`prebuilts/CURRENT`记录当前使用的包 | 长期 |
| `gs://<项目>-gk3-cache` | `.repo`缓存（8个分片）、ccache（`ccache/ccache.tar`）、每次构建的源码包（`src/<提交>.bundle`）与统一启动入口（`gk3boot/<提交>/`） | 缓存长期，源码包与统一启动入口30天 |
| `gs://<项目>-gk3-logs` | 每次构建一个目录（以实例名命名）：`build.log`、`result.json`、`error.log`、`soong.log`、`ninja_log.zst`、`kernel-logs.tar.zst`、`gk3boot.log`，失败时另有`m.log.zst`与`repo-sync.log.zst` | 30天 |
| 本仓库的Releases | 产物 | 长期 |

## 安全

- workflow只能手动发起（`workflow_dispatch`）。Google Cloud只为本仓库`main`分支上的`build.yml`的手动运行签发凭据，条件中固定了组织与仓库的ID。
- workflow使用的服务账号`gk3-dispatch`可以管理本项目中的实例与磁盘（项目中只有构建实例），附加到实例上的服务账号只能是`gk3-builder`；它可以读取日志桶与缓存桶（源码包、`.repo`缓存、ccache），向缓存桶添加源码包与统一启动入口，但不能读取存放预置文件的桶。
- 构建实例的服务账号`gk3-builder`只能读取预置文件、读写缓存与日志桶，并删除实例；它无法创建实例。
- arm64 job同样以`gk3-dispatch`登录，并在登录后运行gaokun-android的构建脚本（`build-prebuilt.sh`、Makefile与主机单测）。这些脚本因此可以使用该账号的权限，范围比构建实例的`gk3-builder`更宽。所运行的只是gaokun-android某个分支上的代码。容器只挂载源码目录，拿不到凭据。该job的`GITHUB_TOKEN`只有读权限。
- 构建实例需要运行从网上同步的整套crDroid源码，它拿到的是本次运行的`GITHUB_TOKEN`，而不是长期有效的令牌。该令牌在运行期间（最长约6小时）对本仓库有写权限：可以管理Release与附件、推送`main`以外的分支和标签。为限制它的影响：
  - `main`分支受规则集保护，只有仓库管理员可以推送或合并，该令牌无法修改流水线本身；
  - 已发布的Release不可修改（不可变发布），其附件与标签无法被替换或删除；
  - 发布前，workflow核对草稿中的附件与构建实例报告的文件一一对应、大小一致，并删除其他附件。
  如需彻底不让构建实例持有GitHub令牌，可以改为由构建实例将产物上传至GCS、再由workflow转存到Release，代价是可能产生GCS出站流量费用（按标价每次构建约0.2美元）。

## 一次性准备

1. 安装Google Cloud CLI与GitHub CLI，执行`gcloud auth login`、`gcloud config set project <项目ID>`与`gh auth login`。
2. 结算账号须为付费账号（免费试用账号最多只能同时运行8个vCPU）。确认us-east1的C3D CPU与Spot CPU配额各不少于60个、Spot本地SSD配额不少于1500 GB。默认配额（64个CPU、1500 GB）恰好够一台实例使用。
3. 执行：

```sh
./gk3cloud setup                          # 启用API，创建服务账号、角色、GCS桶与Workload Identity Federation
./gk3cloud inputs <预置文件包目录>         # 上传预置文件包，并设为当前使用的包
```

`setup`最后打印的`workload_identity_provider`与`service_account`须与`.github/workflows/build.yml`中的一致。

## 费用

| 项目 | 费用 |
|---|---|
| 构建实例（`c3d-standard-60-lssd`，Spot） | 每小时约0.72美元；有缓存的构建约55分钟，约0.67美元 |
| 冷构建（ccache与`.repo`缓存均为空） | 约100分钟（估算） |
| GCS存储（`.repo`缓存约100 GB，ccache不超过20 GB） | 每月约2–3美元 |
| 产物上传 | 构建实例使用Standard网络层级，每月前200 GiB出站流量免费 |
| GitHub Actions与Releases | 公开仓库免费 |

实测（2026年11月，60核，有缓存）：准备阶段约7分钟，`m bacon superimage`约48分钟，其中前约4分钟为Soong/Kati分析。
