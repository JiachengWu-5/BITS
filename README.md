# BITS - Bird Identification Terminal System

<p align="center">
  <img src="assets/images/app-icon.png" alt="BITS" width="220">
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-blue.svg" alt="License: GPL-3.0"></a>
  <img src="https://img.shields.io/badge/platform-Android%20arm64-green.svg" alt="Platform: Android arm64">
  <img src="https://img.shields.io/badge/version-1.4.4%20(444)-orange.svg" alt="Version 1.4.4 (444)">
</p>

BITS（Bird Identification Terminal System）是一款在手机本地运行的鸟类识别应用。它把两部分结合起来：

- **声音识别**来自 [BirdNET Live](https://github.com/birdnet-team/birdnet-live-app)，使用设备端的 BirdNET+ 模型；
- **照片识别**来自 [OSEA](https://github.com/sun-jiao/osea_mobile)，使用其鸟类检测与分类模型。

识别全部在设备上完成，不需要联网。图鉴资料是可选项，只有在你主动下载时才会联网。

> **关于 BITS / About BITS**
>
> BITS 是 BirdNET Live（MIT 许可）的修改版，加入了来自 OSEA（sun-jiao/osea_mobile，GPL-3.0 许可）的照片识别功能。由于包含 GPL 代码，BITS 整体以 **GPL-3.0** 许可证发布，见 [LICENSE](LICENSE)。BirdNET Live 原有的 MIT 许可证保留在 [LICENSE-MIT-BirdNET-Live](LICENSE-MIT-BirdNET-Live)。BITS 是独立项目，**与 BirdNET 团队无关，也未获得 BirdNET 团队的认可或背书**。第三方组件及其许可见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
>
> BITS is a modified version of [BirdNET Live](https://github.com/birdnet-team/birdnet-live-app) (MIT) that adds photo identification based on [OSEA](https://github.com/sun-jiao/osea_mobile) (GPL-3.0). Because it includes GPL code, BITS as a whole is licensed under **GPL-3.0**; see [LICENSE](LICENSE). The original MIT license of BirdNET Live is kept in [LICENSE-MIT-BirdNET-Live](LICENSE-MIT-BirdNET-Live). BITS is an independent project and is **not affiliated with or endorsed by the BirdNET team**. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party components and their licenses.

## 目录

- [功能](#功能)
- [在 Android 上安装](#在-android-上安装)
- [从源码构建](#从源码构建)
- [模型文件](#模型文件)
- [许可证](#许可证)
- [致谢](#致谢)

## 功能

首页有四个入口：**Live**、**实时取景识别**、**文件分析**、**批量分析**。另外还有会话列表、探索、设置和帮助。

### 声音识别

- **Live**：实时聆听周围的声音并用 BirdNET+ 识别物种，结果会显示在滚动的声谱图上，并保存为会话记录。
- **文件分析**：导入已有的录音文件进行离线分析。

### 照片与相机识别

- **实时取景识别**：打开相机，实时识别取景框里的鸟，并在画面上标出结果。
- **批量分析**：一次选择多张照片和多段录音。照片用 OSEA 图像模型识别，录音用 BirdNET。结果可以按**结果**、**按物种**、**按日期**、**名录**、**未识别**查看，并导出 CSV。带检测框的照片可以把当前标注样式（常规或雷霆大字）画进图片，保存到本机相册的 `Pictures/BITS` 文件夹；保存前可选择隐藏置信度。在结果列表里点按照片结果仍会打开详情页；长按一张照片，或在照片详情页、全屏标注图上长按，会弹出**保存带标注的图片到本地**。没有检测框、或原文件已不在本机时，不提供保存。在照片详情页点按标注图会全屏查看。全屏里对照片可做的操作与详情页标注图相同：双指缩放和拖动、长按保存、**保存标注图**，以及切换标注样式（含雷霆大字）；全屏图会跟着换成所选样式。用关闭按钮、系统返回键，或在未放大时再点按即可退出。长按全屏图不会因此退出。全屏不提供地点重识别。原文件已不在本机时不能全屏查看。实时取景里**保存到批量记录**的照片同样可以这样导出。若照片 EXIF 中含有 GPS 或拍摄时间，会一并保存。
- 照片会按 EXIF 方向转正后再识别。

### 照片检测流程

照片检测使用 SSD MobileNet 为主、YOLOv10n 为辅的混合检测，按阶段依次尝试，后一阶段只在前面都没有找到鸟时才运行：

1. SSD 全图检测（阈值 0.50）；
2. SSD 在四周加灰边、缩小后的图上再检测一次（阈值 0.35）；仍没有找到时，用 YOLOv10n 依次做全图检测和灰边检测（阈值 0.25）；
3. SSD 把原图切成 2×2 块分别检测（阈值 0.35）；
4. SSD 把原图切成 3×3 块分别检测（阈值 0.35）。

YOLOv10n 只用于第 2 阶段的兜底，不用于分块检测。

- **批量照片**和**保存到批量记录**时拍下的照片会启用完整的上述检测（同样是前一阶段找到鸟就不再往后）。
- 一张照片最多保留 6 个检测框，每个框单独识别。
- **重复框抑制**：检测后按检测分数从高到低处理，如果一个框与已保留的框高度重叠（IoU ≥ 0.50），或者大部分落在已保留的框内（较小框被覆盖的比例 ≥ 0.75，且 IoU ≥ 0.25），就去掉这个分数较低的框。识别完成后还会再做一次：两个框识别为同一物种且有一定重叠（IoU ≥ 0.25，或较小框被覆盖的比例 ≥ 0.70）时去掉分数较低的框；较小的框几乎完全落在较大的框内（被覆盖比例 ≥ 0.85）、面积小于较大框的 75%、且置信度没有明显高于较大框（高出不到 0.10）时，也视为同一只鸟的局部框去掉。这样同一只鸟不会被重复框出，位置分开的不同鸟仍会各自保留。
- 识别时对三种亮度（gamma 1.0、0.7、0.5）分别计算，把三次的输出取平均作为结果。如果第一次（gamma 1.0）在加上位置先验后的第一名置信度已经达到 0.85，就直接采用这次结果，不再计算另外两种亮度。
- 照片结果**不设置信度门槛**，每个框显示前 3 个候选物种及置信度。批量分析里可调的置信度门槛只用于录音。
- 如果四个阶段都没有检测到鸟，这张照片归入“未识别（未检测到鸟）”。

### 实时取景的性能处理

为了降低手机发热和耗电，实时取景使用了较轻的流程：

- 检测器处理的画面最长边缩到 320 像素；
- 每一帧先做全图检测；没有找到鸟时，每次最多轮流尝试一个额外阶段（灰边、2×2 或 3×3），不会每帧都跑完全部兜底检测；
- 每一帧的全图检测只用 SSD；只有轮到灰边兜底阶段仍未检出时，才会接着用 YOLOv10n 做全图和灰边检测；
- 实时画面中的鸟种识别只使用一种亮度（gamma 1.0）；
- 位置几乎不动（IoU ≥ 0.72）、且置信度较高的框，会在最多 5 帧内沿用上一次的识别结果；
- 连续帧中位置相近的框，置信度会与上一帧做平滑，减少标签闪烁；
- 鸟停着不动、沿用缓存结果时，检测间隔会适当放长；画面长时间没有鸟、也没有变化时，会进一步降低检测频率。

点**保存到批量记录**时，应用会重新拍一张照片，并用完整的四阶段检测和三种亮度识别，结果存入批量分析记录。

### 地区与时空先验

- 照片识别和声音识别**共用一个地区与先验设置**（“地区与先验设置”）。位置来源可以选**关闭（全球候选）**、**手动坐标**或**跟随应用位置设置**；先验类型可以选**时空先验（地点 + 季节）**或**地区先验（全年分布）**。没有保存过设置时，默认是“跟随应用位置设置”加“时空先验”。
- 先验来自随应用打包的 **BirdNET+ Geomodel V4.0**。它根据经纬度和一年中的周数（1–48 周）给出各物种的出现分数。
  - **时空先验**：用所选地点和周数计算。
  - **地区先验（全年分布）**：在所选地点分别计算第 6、18、30、42 周，每个物种取四季中的最高分。
- 先验只是**软加权**：在该地点（和季节）越常见的鸟种，识别分数提高得越多，加分随 Geomodel 分数连续变化；其他鸟种不会被删除，只是相对排后。
- **实时取景**固定使用时空先验，不使用手动周数。开始前会询问是否允许查询手机当前时间和位置。允许后，用这次查到的时间和位置计算时空先验；位置来源为“关闭”时不加先验；“手动坐标”时仍用输入的坐标。不允许时，本次不查询手机位置，也不加当前位置先验。
- **批量照片**开始前会询问是否允许查询手机当前时间和位置。默认先验类型是**时空先验（地点 + 季节）**，只有用户改成“地区先验”时才用全年分布。位置按以下顺序决定：
  1. 在单张照片详情页为这张照片单独指定了地点时，用这个地点；
  2. 位置来源为“关闭”时，不加位置先验；
  3. 照片 EXIF 中有 GPS 时，用照片的 GPS；
  4. 位置来源为“手动坐标”并填写了坐标时，用这组手动坐标；
  5. 本次允许查询且取得了手机当前位置时，用这个位置；
  6. 其他情况不加位置先验。不允许查询时，没有 GPS 的照片保持不加位置先验。

  在单张照片详情页可以用**使用当前位置**、**选择地点**或**在地图上选点**填入纬度和经度，也可以继续手动输入。选择地点使用应用内打包的离线地名列表（香港观鸟点和主要地区），坐标来自公开地名坐标。地区与先验设置里的手动坐标也可以用同样方式填写。
  在单张照片详情页也可以清除这张照片的位置先验后重新识别。
- **周数**：时空先验的周数默认按照片的 EXIF 拍摄时间计算。照片没有 EXIF 拍摄时间时，若本次允许查询手机时间，则用查询到的当前时间；否则仍按文件修改时间或当前时间计算。设置里可以手动填写周数（1–48）。照片有拍摄时间（EXIF 拍摄日期，或没有 EXIF 时的文件修改时间）时，共用的手动周数不会覆盖它；只有拍摄时间为空的照片才会使用共用的手动周数。在单张照片详情页为这张照片单独指定的周数优先。
- **声音识别**（Live、文件分析和批量分析中的录音）也使用同一套时空先验或地区先验：Geomodel 分数达到一定值的鸟种会得到加分。声音按共用设置的位置计算，批量分析中的录音不使用录音文件自身的位置；共用的手动周数对声音生效，没有手动周数时按当前时间计算。

### 标注样式

实时取景画面和批量分析中的照片详情页有同一个样式切换按钮，可以在两种样式之间切换：

- **常规**（默认）：黄色圆角检测框，标签为白色文字、半透明黑色底。
- **雷霆大字**：在画面中央用大字显示物种名，下方显示置信度百分比；不画检测框和角落标签。画面中有多只鸟时，只显示置信度最高的那一只。

导出标注图时沿用详情页当前的标注样式。打开**隐藏置信度**后，常规标签只保留物种名（未识别时仍显示“未识别”），雷霆大字只保留中央物种名、不再显示百分比。

### 录制

- 实时取景可以录制视频。开始录制前可以选择**不带框**或**带框和标签**，每次录制只保存一个文件。
- 选择“带框和标签”时，录制结束后会把当时画面上的框和标签（按当时的标注样式）写入视频。如果写入失败，会保留不带框的原视频。
- 录好的视频在右上角“录制的视频”中查看或分享。

### 离线图鉴资料（可选）

- 鸟种照片和离线介绍**不随应用打包**。
- 在“探索”页点**下载图鉴资料**即可下载，之后可以点**删除图鉴资料**删除。
- 按应用内的估计，下载约 215 MB，安装后占用约 145 MB。

### 其他

- 保留了 BirdNET Live 的会话回顾、探索、设置等功能。
- 界面支持多种语言，包括简体中文。

## 在 Android 上安装

1. 打开 [Releases 页面](https://github.com/JiachengWu-5/BITS/releases)，下载最新版本中的 APK（1.4.4 为 `BITS_144.apk`）。
2. 把 APK 传到手机上并打开它。如果系统提示，请允许从该来源安装未知应用。
3. 按提示完成安装。

说明：

- 发布的 APK 只包含 **arm64-v8a**，适用于大多数较新的 Android 手机；最低系统版本为 Android 7.0（API 24）。
- APK 使用 Android 调试证书签名，可以直接侧载安装。
- BITS 的应用包名与 BirdNET Live 相同（`de.tu_chemnitz.mi.kahst.birdnet_live`），所以安装时会**覆盖**已安装的 BirdNET Live 或 BITS。
- 当前版本号为 1.4.4，版本代码（versionCode）仍为 **444**。如果手机上已安装版本的版本代码也是 444，系统可能不会把它当作更新；这时可以先卸载再安装（卸载会清除应用内的数据）。

## 从源码构建

### 准备

- [Flutter SDK](https://flutter.dev/docs/get-started/install)（Dart 3.13 或更高版本）
- [Git LFS](https://git-lfs.com/)，用于下载较大的 ONNX 模型文件
- [Android SDK](https://developer.android.com/studio)（可通过 Android Studio 安装）

### 获取源码

```bash
git clone https://github.com/JiachengWu-5/BITS.git
cd BITS
git lfs install
git lfs pull
flutter pub get
flutter gen-l10n
```

新克隆后不要跳过 LFS 这一步。`assets/models/` 下的两个 BirdNET+ `.onnx` 文件由 Git LFS 管理；如果只有指针文件，应用虽然可能编译成功，但运行时会加载模型失败。OSEA 的模型文件直接保存在仓库中。

### 构建 Android APK

```bash
flutter build apk --release --target-platform android-arm64
```

生成的 APK 位于 `build/app/outputs/flutter-apk/app-release.apk`，已包含模型，可以直接安装。没有配置签名密钥时，release 构建会使用调试证书签名。

也可以连接手机后直接运行：

```bash
flutter devices
flutter run
```

### 检查

```bash
flutter doctor
flutter analyze
flutter test
```

## 模型文件

BITS 在设备本地运行，模型随应用一起打包：

- `assets/models/BirdNET+_V3.0_Global_10K_FP16_BNL.onnx`：BirdNET+ 声音分类模型（Git LFS）
- `assets/models/BirdNET+_Geomodel_V4.0_Global_10K_INT8_BNL.onnx`：BirdNET+ 地理位置物种模型（Git LFS）
- `assets/models/osea/ssd_mobilenet.onnx`：照片中鸟的检测模型（主检测器）
- `assets/models/osea/yolov10n.onnx`：YOLOv10n 鸟类检测模型，用于灰边阶段的兜底检测
- `assets/models/osea/bird_model.onnx`：OSEA 鸟种分类模型

## 许可证

- **BITS（本仓库）**：以 [GNU 通用公共许可证第 3 版（GPL-3.0）](LICENSE) 发布，因为它把 BirdNET Live 与 OSEA 的 GPL-3.0 代码组合在一起。
- **BirdNET Live（上游）**：原始 BirdNET Live 源代码采用 [MIT 许可证](LICENSE-MIT-BirdNET-Live)。
- **第三方组件**：见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
- **模型**：随附的 BirdNET 模型权重采用 [Apache 许可证 2.0](MODEL_LICENSE)。
- **负责任使用**：请参阅 BirdNET 的 [可接受使用政策](ACCEPTABLE_USE.md)。

BITS is distributed under the GNU General Public License v3.0. It is a modified version of BirdNET Live (MIT) combined with photo identification from OSEA (GPL-3.0). BITS is independent and is not affiliated with or endorsed by the BirdNET team. The bundled BirdNET model weights are licensed under Apache 2.0; see [MODEL_LICENSE](MODEL_LICENSE). Third-party components keep their own licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## 致谢

- 感谢 [BirdNET Live](https://github.com/birdnet-team/birdnet-live-app) 的开发者：Stefan Kahl、Andy Börner、Max Mauermann、Raja Charlotte Seifert、Mario Lasseck、Simon Verdon、Thomas Wilhelm-Stein、Connor M. Wood、Maximilian Eibl、Jörg Müller 和 Holger Klinck。BITS 的声音识别和应用基础来自他们的工作。
- 感谢 [OSEA](https://github.com/sun-jiao/osea_mobile) 的作者 Sun Jiao，BITS 的照片识别基于 OSEA。
