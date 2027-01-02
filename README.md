# Sound Archive v0.13.4

适用于 iOS 26 和 iPadOS 26 的独立 Sony 耳机控制与数据档案工具。App 使用系统提供的配件通道，可导入你选择的 Sound Connect 数据包，不能直接读取其他 App 的沙盒。

## 耳机

空间音频实验室 → 点头与摇头测试。WF-1000XM5 通过 MDR 控制通道报告 FF 能力后，可单独测试 20 秒。戴好双耳，面向前方交替点头和摇头，无需拨打电话。离开页面、切到后台或切换输出会请求结束，若意外断连则无法确认退出。不会更改手势开关或模拟接听电话。

[Sony 手势说明](https://helpguide.sony.net/mdr/hpc/v1/en/contents/TP1001274110.html) · [社区整理的 MDR v2 表 1](https://github.com/mos9527/SonyHeadphonesClient/blob/04fedecb36ba26f57b0523962da947a1fa80ceb4/libmdr/include/mdr/Generated/ProtocolV2T1.hpp#L9001)。训练请求 F4/10，状态 F5/10，动作 F9/10。该实验仅统计离散事件，不能由此推算航向、角速度或连续姿态。实际回报依耳机固件而定。

在系统蓝牙中连接耳机，再打开「耳机」标签。如果控制通道已被占用，先退出 Sound Connect。通道握手成功后才显示「已连接」。右上角菜单可以刷新、断开和查看诊断。

- 首页将 `YY2963` 显示为 **WF-1000XM5**。型号识别也覆盖 WH-1000XM5、WF-1000XM6、WH-1000XM6 和常用 1000X 系列名称。首款专属图形为用 SwiftUI Canvas 绘制的 WF-1000XM5，支持黑色、银色及单耳状态。其他机型暂用对应类型的系统图标。
- 左右耳连接状态优先于缓存电量。断开一侧显示「未连接」。固件没有提供独立连接状态时，耳塞的零值按离线占位处理。明确在线的耳塞与充电盒可显示真实的 0%。
- 在「均衡器」右侧切换耳机返回的预设，或进入「自定义音效」。三段调音将低音、中音、高音分别映射到相邻两段。六段精调依次为 Clear Bass、400 Hz、1 kHz、2.5 kHz、6.3 kHz、16 kHz，范围为 −10 到 +10 档。
- 松手后写入耳机的手动预设。App 会核对预设编号及全部六个返回值，未确认时显示上次读到的设置，可重试。重置会将六段全部设为 0。自调只对上报兼容参数的设备开放。

### 所有设备设置

首页在首次握手前隐藏设备图。收到颜色后按型号保存在本机，下次启动或重连时沿用，直到耳机回复最新颜色。

- 连接耳机后进入「所有设备设置」，查看智能免摘、DSEE Extreme、双设备连接、左右耳触控、头部动作与摘下暂停。可用项取决于耳机返回的能力和当前值。修改会触发回读，未确认时可手动刷新。更改双设备连接可能断开蓝牙，App 会先征求确认。
- 「找到你的均衡器」按低、中、高三个范围逐步试听。每次试听都会写入耳机的手动预设。恢复起始音效会切回原预设，无法还原原先未启用的手动预设内容。
- 支持独立优先模式的设备可以切换音质与稳定性。WF-1000XM5 使用另一种连接协议，当前提供输出类型、系统输出选择器与[音质说明](https://helpguide.sony.net/mdr/2963/v1/zh-cn/contents/TP1000781834.html)。更换 Classic/LE 配对方式、关联 Auto Switch 扬声器或进行 360 Reality Audio 耳形优化，请使用相应的官方设置指南。

## 空间音频实验室

在耳机首页打开「空间音频实验室」。戴好耳机并调低音量，点「开始试听」。内置雨声按预设路线从正前方经右侧、后方、左侧回到前方，每圈 12 秒。点圆周可结束绕行并指定声源方向。该演示与耳机转动无关。两种播放方式互斥，切换前先停止试听。

### App 声场

- 「原音 / 空间音频」在同一个播放位置以约 25 毫秒的淡入淡出切换。保留已经分离的声部、静音和独听设置。暂停、拖动进度和循环播放都无需重新分离。试听音量只影响监听。
- 普通立体声可用「中置聚焦」把左右声道中相似的内容向前方集中。这是基于相关性的处理，无法单独识别人声。使用「双耳时差」微调参考时差，100% 为默认值。只使用通用人头响应，不采集耳形。
- 「导出双耳 WAV」在本机按当前声场、分层、独听和静音选择生成一遍完整的 24 位双声道混音，包括房间尾音。导出时按正对前方计算，保留手动声场方向及雨声绕行，忽略头部动作、进度、循环和试听音量。保存后可以在其他播放器中听，建议关闭额外的空间化。导出不会创建 Dolby Atmos 元数据，也无法给其他 App 正在播放的音乐添加效果。

- 双耳渲染使用 [MIT KEMAR 弥散场响应](https://sound.media.mit.edu/resources/KEMAR.html)，Bill Gardner 和 Keith Martin，1994，MIT Media Laboratory。将方向相关的音色和双耳到达时差分开插值，采用带限重采样、低频补偿与方向切换淡化。四种环境分别模拟近墙反射、扩散和高频衰减。按声部拖动方位和距离，可调仰角与反射量。需要重建内置响应表时，用 Python 3 和 NumPy 执行 `python3 Tools/build_hrtf.py /path/to/diffuse.zip`。使用耳机姿态时可启用水平角预测，上限 80 毫秒和 10 度。
### 耳机动态追踪

1. 在实验室选择「App 声场 → 耳机传感器」，使用内置雨声。可单独打开「同时尝试蓝牙 HID 直连」及「未找到时搜索 WF-1000XM5 广播」，首次验证保持主动请求关闭，无需更改 Sony GATT。
2. 点「定点验证左右转头」。这会开启循环、切为固定正前方的空间雨声并关闭自动绕行。先正视前方，姿态连续后依次向左右转动约 20° 并各停半秒。向右转时声音应移向左耳。只把耳机通道的连续转动计入左右验证，校准或坐标系重置后重新计数。
3. 停止后展开「上次播放的追踪报告」。回调和轮询都没有新样本、HID 也没有通知时，没有可供播放使用的动态姿态。若报告表为零，切换上报开关不会产生标准报告。单独的「检测耳机传感器直连」可对照不启动音频时的结果。
4. 追踪报告区分接口可用性、原始回调、新轮询样本、时间或数值异常、HID 通知和实际采用的帧数。显示的频率是 App 取样频率。运动更新在耳机输出建立后启动，没有新样本时会试用轮询并重新订阅一次。只收到旋转向量时从角度差估计水平转速，按校准时的三维坐标系对齐。

- 「同时尝试蓝牙 HID 直连」默认关闭。默认检查系统可见且已连接的同型号配件。单独打开「未找到时搜索 WF-1000XM5 广播」后，未匹配时会尝试在 3 秒内只读重连同一音频输出上已读取过的配件（标识仅保留在本次运行内存中），未成功再前台扫描 6 秒，只对唯一同型号、可连接的候选尝试只读连接。广播名称不能证明身份，请确保附近只有自己的同型号耳机。仅尝试订阅符合 [Android Head Tracker](https://source.android.com/docs/core/interaction/sensors/head-tracker-hid-protocol) 标识和描述符布局的报告，支持 13 字节数据和带匹配报告编号的 14 字节数据，默认只读。对 WF-1000XM5 还会在六个已知服务内检查标准报告与包含的 HID 子服务。逐个服务核对，扩展路径不读取未知特征内容，不写入控制参数。「主动请求陀螺仪上报」另行开启后，仅对 WF-1000XM5，在主 HID 服务的参考描述匹配、通知已确认且传感器原本关闭时请求设备定义的最短间隔和全功率事件。结束时尝试恢复，断连时无法保证恢复。此功能不替代系统管理的经典蓝牙 HID。若服务不可见或没有数据，不能动态追踪。分享报告仅包含状态、角度统计、服务与能力代码和帧计数，不含设备地址、序列号或原始帧。

- 在实验室中连续检测同一音频输出时，比较两次成功读取的公开服务。仅在本次页面会话中保存对比基准。可使用「读取 Sony GATT 状态」直接通过 MDR 查询，无需扫描蓝牙。单独确认更改后，最长约 8 秒内分次回读，只有连续两次目标值相同才确认成功。若持续显示开启，请检查 Sony | Sound Connect 中的「服务链接」，再回到 App 重新读取。更改 Sony GATT 开关时，耳机可能重连或调整互斥功能。该设置保存在耳机中，可重新检测后手动切回。此开关不能保证开放 HID 头追。
- 手动检测时，若 WF-1000XM5 的 MDR 控制通道与输出型号匹配，会按[公开协议定义](https://github.com/mos9527/SonyHeadphonesClient/tree/04fedecb36ba26f57b0523962da947a1fa80ceb4/libmdr/include/mdr/Generated)区分 B5/B7 头追能力、B2 GATT 设置与可用状态、B3/B6 SAR 传感器优化状态，并在声明 B0 时读取支持的 SAR 服务列表。仅查询已声明的功能，不切换 GATT 或启动校准。控制帧不计入姿态帧数。GATT 开启不代表 iOS 能访问 HID。
- 「检测耳机传感器直连」默认使用 Core Motion，可选并行尝试蓝牙 HID，请缓慢左右转头 8 秒，开启广播搜索时检测约 16 秒。无需启动试听，不中断其他播放器。两路同时开启时，当前通道中断超过 450 毫秒且另一路有连续新帧才切换。耳机姿态中断时，试听声场逐渐回正。8 秒仍未恢复或首次广播搜索满 16 秒后，会停止传感器订阅，继续播放静态声场。可在播放中点「重试直连」。只有主动选择前置追踪才会使用摄像头。
- 使用 Apple Music 时可在「设置 → App → 音乐 → 杜比全景声」选择「始终打开」，查看歌曲播放页的 Dolby Atmos 标志。硬件 EQ 仅切换耳机已有预设，按蓝牙输出记住首次试听前的预设。试听后点恢复，等耳机确认。不会对其他 App 的音频分轨或强制开启系统头追。
- [Sony 的头部追踪说明](https://www.sony.co.uk/electronics/support/wireless-headphones-bluetooth-headphones/wf-1000xm5/articles/00303494)未确认 WF-1000XM5 可向 iPhone 第三方应用提供连续姿态。点头接听与连续运动数据是两种功能。
- 可选的前置追踪仅适用于手动选择该模式的用户。把 iPhone 竖直固定在面前，正视屏幕点「正面校准」。[ARKit](https://developer.apple.com/documentation/arkit/arframe/captureddepthdata) 提供面部姿态，收到原深感深度帧时还会在面部附近取深度中值，用与校准位置的距离差调节声场。深度帧不可用时仅按姿态渲染。仅本机处理，不保存、不上传画面或面部数据。丢失面部追踪 10 秒后停止。
- 向右转头，正前方的声音应移向左耳。可对比头部跟随和固定声场，调整声源方位、宽度和空间反射。建议在控制中心关闭额外的立体声空间化。蓝牙传输延迟会影响定位。

### 音乐分析

可从「文件」中选择用 Sound Archive 打开 FLAC，或在空间音频实验室选择本地音频。支持无保护单、双声道音频，最长 10 分钟。文件名中的 DSD 不影响导入。检测到标准 DoP 标记或原生 DSD 时会提示先转换为 PCM。系统无法解码 FLAC 时会用 [dr_flac](https://github.com/mackron/dr_libs/blob/45b0d43457fbfa531080f960d810561fac4fad1f/dr_flac.h)（MIT-0）分块读取，长 FLAC 仅载入前 10 分钟。导入使用本地临时副本，备用解码还需临时 PCM 存储空间，结束后清理。超过 96 kHz 或 1600 万帧时，按时长降采样至 48、44.1、32 或 24 kHz，不修改原文件。「快速分层」离线采用短时傅里叶变换、左右声道相关性和谱通量估算中置、低频、瞬态及伴奏。各层可能包含多种乐器。

「AI 六声部分离」使用 [HTDemucs 6S Core ML](https://huggingface.co/GOVO/HTDemucs_6S_CoreML/tree/f7f11bf599d5aa5fd5af0355ea7bffec72c0b7b8)，单独下载约 77 MB，新增吉他和钢琴，保留两者的立体声。可分别静音或独听，独听优先。

「AI 四声部分离」使用 [HTDemucs Core ML](https://huggingface.co/mlboydaisuke/HTDemucs-CoreML/tree/730418d2866d3028d97401b6a4707ef483570fc7)，首次确认下载约 105 MB，验证三个文件后在本机编译。使用 CPU 分段推理，双声道复频谱和波形共同重建，分段重叠淡化。分析时请保持前台。旧版 safetensors 缓存在新模型编译后清除。原始音频不会上传，失败时给出错误并使用快速分层。模型不随 IPA 分发。

### iPhone 系统

原始单声道与立体声保持原布局，分层后按 MPEG 5.1 A 布局混音。用 [AVPlayerItem](https://developer.apple.com/documentation/avfoundation/avplayeritem/allowedaudiospatializationformats) 请求系统空间化，开始播放后在控制中心长按音量条管理。是否提供空间化或头部跟踪由 iOS 和耳机决定；无支持时仍可普通播放。App 不会强制启用系统开关，无法接管其他 App 或 Apple Music 的播放。这是基于声部分离的自制混音，不包含 Dolby Atmos 对象元数据。

系统播放的临时音频在释放播放器时清除。离开页面、转到后台或切换输出会停止试听。音频不上传、不参与 Sony 同步。

## 使用报告

选择设备及 7 天、30 天或 12 个月，点按柱形图查看单日或单月数据。档案较早时默认定位到最近一条使用记录所在的日期。按当地日历拆分跨午夜会话的时长，同一次使用只计一次。累计指标按设备计算增量，未确认单位的计数不计入收听分钟。

### 听歌报告

「使用报告 → 总览 → 听歌报告」支持按歌曲、歌手、专辑、时段和设备查看播放时长排行及最近播放。7 天和 30 天范围以所选来源的最新播放为截止日，按片段开始日期归类。

- 系统音乐记录默认关闭。授权后仅在应用前台、已连接的 Sony 耳机是音频输出时，按系统音乐播放器进度估算实际播放时间。切歌、暂停或跳转可能拆分片段，无法获取其他应用的全局播放历史。耳机使用时长与歌曲统计各自独立。
- 支持 Apple Music Play Activity.csv、Spotify 详细或普通播放历史 JSON，以及自备 UTF-8 CSV。自备表头为「歌曲名,歌手,专辑,播放时间,播放时长秒」，时间使用本地 yyyy-MM-dd HH:mm:ss 或 ISO 8601。单文件上限 64 MB，缺少曲名、有效时间或时长的行会跳过。
- 相同文件导入会去重，不同来源可能重叠，可分开查看。导入历史未指定耳机时不会归到当前设备。记录只在本机保存，未加入 Sony 同步或档案 JSON 导出。清除歌曲记录会停止后续采样。

## 云端同步

在「设置 → 云端同步」登录或切换 Sony 账号。首次使用前请确认目标账号。启动、切换账号和成功导入时默认自动检查待同步记录。可关闭自动同步并改用「立即同步」。

1. 新导入的本机使用与安全聆听记录归属导入时的账号。只处理有明确归属、属于当前账号且尚未同步的记录。已从云端恢复的数据、耳机设置和未知表不会自动上传。
2. 旧版档案和未登录时导入的记录留在本机。进入「确认历史记录归属」，按设备和数据类型选择并确认后再上传。未选择的记录保持原状。重复导入同一条记录不会替它确认归属。
3. App 在临时副本上合并 SQLite，保留云端已有行，跳过重复内容。覆盖前在「文件 → 我的 iPhone → Sound Archive → SoundArchive-CloudOriginals」保存原件，并复查云端是否变化。没有新增行就跳过文件上传。
4. 首次建立备份需要对应的官方 SQLite 表结构。老档案缺少结构时，可重新导入原 ZIP。遇到旧版 Realm 云备份、不兼容结构或唯一键冲突时停止该类写入。先在 Sound Connect 更新旧版备份，核对记录后再重试。
5. 文件上传后提交元数据，重新下载核验后更新本机状态。中断后保留待办。下次同步会检查内容摘要，必要时补交同一账号同一文件的元数据。Sony 接口分多次请求，仍应避免同时用其他设备修改同一份云备份。
6. 「从云端恢复到本机」只下载和导入。「手动对齐官方数据包」会展示差异，另行确认后才覆盖相应云端文件。

## 早期版本记录\n\n下面记录旧版功能与名称，当前入口和同步规则见上文。

- 界面结构（v0.6.0 起参考 Sound Connect 原版，去掉新闻模块）：底部三个标签「我的设备」「探索」「菜单」。「我的设备」大标题为当前耳机型号，包含设备卡、电量、降噪与环境声、均衡器、连接设置与使用数据摘要；「探索」展示总览、指标、统计、设备四个分区（无新闻/资讯）；「菜单」包含 Sony 账号、云端备份与同步、数据对齐、数据管理、诊断与关于。
- v0.3.4 数据展示重构：总览与设备页以「累计使用时长 / 使用次数 / 使用天数 / 最近使用」为核心，使用数据以小时分钟等可读单位展示；统计页提供设备排行、月度趋势与星期分布；跨本地 ZIP 与云端备份的重复记录按「设备 + 时间 + 数值」合并去重；日期统一为「2025年10月11日 08:52」等中文格式；卡片改为磨砂材质（`ultraThinMaterial`）替代玻璃效果；数据中心移除「只读接口测试」入口，云端备份同步页移除顶部说明卡片。
- 指标独立时间线：累计声音压力、累计聆听时长、单次使用时长、每日使用记录分别查看。
- 累计型字段按设备分组计算相邻快照增量；处理数值下降和 `rtc_reset_counter` 变化，避免跨设备直接相减。
- 统计视图：月度使用时长、设备使用分布、累计使用概览。
- 设备档案：从 `StoredDevice.sqlite` 的 `ZSTOREDDEVICE.ZDATA` 及设备表提取型号、设备标识、颜色和固件信息（字段存在时）。
- 数据合并：导入时按表名与规范化行内容生成哈希，不再把数据库文件名放进去重键，因此主库和内容相同的备份库可以跨文件去重。
- 导出：将已解析记录、设备档案、导入历史和原始行 JSON 负载导出为 JSON 文件；尚未解析的 Realm 原文件不包含在导出中。
- ZIP 解压增加路径遍历检查；SQLite 以只读方式打开。
- 保留中国区 Sony 云端接口探测页代码（数据中心已移除入口）；凭据仅在当前页面内存中使用，测试结束后清空。
- 耳机控制走 iAP2：耳机需先在系统蓝牙中连接并退出 Sound Connect；App 不读取系统蓝牙列表，也不会自动修改系统蓝牙设置。
- 探测页新增「登录 Sony 账号（手机号 / 验证码）」：内嵌官方登录页走 OAuth2 授权码 + PKCE，登录成功后自动填入 Access Token。登录态在 App 内各页面共享并保存在本机钥匙串，Access Token 过期时用 Refresh Token 自动续期；登录后显示脱敏账号名（如 `138****1234`）。支持多个 Sony 账号共存与切换（账号管理页可切换、单独退出或全部退出），新登录不会顶掉已有账号；「当前账号」与「登录入口」分开展示，点账号栏只进入管理页、不会误退出登录。需要在 `project.yml` 的 `info.properties.SonyAuthClientID` 填入 Sound Connect 的 OAuth `client_id`，或直接在登录面板中粘贴一次（仅当前会话内存）；GitHub Actions 构建时从仓库 Secret `SONY_AUTH_CLIENT_ID` 读取并注入真实值，公开源码中只保留占位符。
- 数据中心新增「云端备份同步」：登录 Sony 账号后列出 Sound Connect 云端备份（`GET /media_data`），通过限时下载地址只读下载 `sl_realm_backup_file` / `yh_backup_file`，用 Realm 动态 API 解析后写入本地档案（设备、声音压力、聆听时长、使用时长、每日使用、徽章）；重复同步自动去重。只读云端，不上传、不修改、不覆盖云端备份。登录后页面在「当前账号」显示脱敏账号名，点进去可切换/管理多个账号；「登录入口」独立成区，登录后变为「登录其他 Sony 账号」。登录状态跨页面共享并保存在本机钥匙串，Access Token 过期时自动用 Refresh Token 续期，续期失败（400/401）才清除该账号会话并提示重新登录。
- v0.5.0 首页改版与自动连接：App 主界面直接是耳机控制页，导航标题使用耳机名称；耳机使用数据摘要显示在首页耳机下方，点击进入二级页面「使用数据」。新增「自动连接」（默认开启）：回到前台、耳机重新可用或 App 启动时自动重连上次使用的耳机，重连按 1s、2s…8s 退避最多 20 次；用户手动「断开控制会话」后不会自动重连，直到再次手动连接。Info.plist 增加 `UIBackgroundModes = external-accessory`，进入后台时尝试用后台任务与配件后台模式保持控制会话，避免切后台即断开；若系统仍回收会话，回前台会自动重连并刷新电量与降噪状态。首页的「可用耳机」仅在未连接时显示，协议列表与日志收进「诊断与连接说明」。
- v0.6.0 原版界面与云端对齐：底部标签改为「我的设备 / 探索 / 菜单」，去掉新闻模块；主界面新增均衡器预设切换（MDR `EQEBB`：读取能力/当前预设并发送 `EQEBB_SET_PARAM`，以耳机回传的 NTFY 为准）；云端备份改为按文件头识别 SQLite（`SQLite format 3`，Sound Connect 2026 年起上传的整库备份）与旧版 Realm，SQLite 复用本地 SQLite 解析口径导入；新增「云端与本机数据对齐」：选择本机 Sound Connect 容器 ZIP，下载云端 SQLite 备份，以云端为底补齐本机独有行（忽略自增 id、按共有列规范化签名去重），预览差异后由用户确认，按实测流程（`GET /media_data/{key}/upload_url` 或 `POST /media_data` → `PUT` 预签名地址 → `PUT /media_data/{key}/meta_data`）上传覆盖云端；上传前自动把原云端备份保存到「文件 → SoundArchive-CloudOriginals」。
- v0.5.1 体验修复：首页主标题改为当前连接耳机型号（如 `WF-1000XM5`）；移除全局 `.tint(.primary)` 与开关的自定义绿色，开关、滑块等控件恢复系统强调色与系统设计语言；环境声滑块状态拆到独立卡片，拖动不再触发整页重算；电量在存在左右耳时不再重复显示「电量」一栏；使用数据摘要与二级页面「使用数据」改为在后台线程按值类型快照一次性汇总，点击进入立即跳转并显示加载态，不再卡顿数秒。
- v0.4.0 新增「Sony 耳机连接与控制」（v0.5.0 起移至 App 首页）（数据中心 → 耳机连接与控制）：通过 External Accessory（iAP2）协议 `jp.co.sony.songpal.mdr.link2` / `jp.co.sony.songpal.mdr.link` 打开控制会话，使用 MDR v2 协议完成握手（协议信息 / 能力 / 设备信息），读取型号、固件、电量（单体 / 左右耳 / 充电盒）与降噪状态（降噪 / 通透 / 关闭、环境声等级 0–20、关注语音），并可切换降噪模式、调整环境声等级与关注语音；页面附带诊断日志。iOS 不允许第三方 App 直接使用经典蓝牙 RFCOMM/SPP，因此与 Sound Connect 一样走 iAP2；同一时间只能有一个 App 持有配件会话，使用前需退出 Sound Connect，且耳机需先在系统蓝牙中连接。控制命令走 `NCASM_SET_PARAM (0x68) / InquiredType 0x17`，最终状态以耳机返回的 NTFY 为准。
- GitHub Actions 使用 `macos-26` runner 构建未签名 IPA（部署目标为 iOS 26.0）。

## 数据导入范围

导入器扫描以下数据库：

- `sl_main_data_repository.db`
- `sl_backup_data_repository.db`
- `your_headphones.db`
- `MDRAdaptiveSoundControl.sqlite`
- `StoredDevice.sqlite`

SQLite 中的可读取表行会保留为 JSON 负载。已映射的字段包括：

- `sl_log_data` / `sl_current_data`：`accumulated_sound_pressure`、`accumulated_view_time`、时间戳及重置计数器。
- `yh_use_time` / `yh_asc_use_time`：开始时间、结束时间与单次时长。
- `yh_headphones_usage_day`：日历日期。
- `yh_badge`：徽章记录。
- `ZSTOREDDEVICE`：设备 JSON 档案。

`sl_main_data_repository.db` 与 `sl_backup_data_repository.db` 如果包含相同行，导入器会跨文件去重。去重依据是表名和规范化行 JSON；若 Sony 后续更改字段顺序或内容结构，仍需重新验证去重结果。

## 指标口径与限制

- `accumulated_sound_pressure` 和 `accumulated_view_time` 按累计快照处理，不会把快照值直接相加。
- 时间线按设备分组，依据前后快照差值计算增量；检测到 `rtc_reset_counter` 改变或累计值下降时，以当前值作为新段起点。
- `accumulated_view_time` 的原始单位尚未由已验证的数据库字典确认，因此以“原始计数（待核实）”显示，不擅自换算成小时或分钟。
- `accumulated_sound_pressure` 也以原始计数显示；未取得 Sony 的标定/换算公式前，不转换为 dB。
- `yh_use_time` 的毫秒时间戳用于计算单次使用时长。不同 App 版本字段语义可能变化，需要用真实导出包继续核验。
- 本机 ZIP 中的 Realm 文件只登记。云端恢复另有只读导入路径，支持已知的旧版 Realm 结构。
- Core Data、Realm 的 WAL/加密数据和 `daily_messages.sqlite` 尚未纳入完整解析流程。
- 设备档案字段会因固件、机型和 Sound Connect 版本变化；没有匹配到设备标识时不会凭空创建设备。

## 中国区云端接口研究（只读探测）

基于用户提供的 Sound Connect iOS 13.4.0 HAR，探测器包含以下请求：

| 用途 | 请求 |
|---|---|
| 匿名备份身份 | `GET /anoid?usage=HPC_Backup` |
| 主数据 Realm 元数据 | `GET /media_data/sl_realm_backup_file/meta_data` |
| 耳机使用数据 Realm 元数据 | `GET /media_data/yh_backup_file/meta_data` |
| 设置属性索引 | `GET /data/property?data_usage=Backup_Sensitive` |
| 设置属性详情 | `GET /data/property/{UUID}` |

请求主机为 `https://hc.sens.bda.ndmdhs.com`。HAR 中这些 GET 请求出现过成功响应；这不能保证其他账户、其他时间或其他 App 版本同样成功。

重要边界：

1. `/anoid` 可能在 Sony 服务端创建临时匿名身份。它不是备份上传，但不应描述为完全没有服务端副作用。页面要求用户明确勾选后才允许执行。
2. 探测与恢复只使用 GET。自动同步和用户确认的手动对齐可请求上传地址，写入合并后的文件及元数据。
3. 探测页的 Access Token 与 `x-anon-share` 只在测试期间存在于页面内存中，不写入 SwiftData、不写入日志，测试结束后页面清空输入。Access Token 可通过「登录 Sony 账号」自动获取，也可手动填入。登录会话（多个账号的 Access Token、Refresh Token、过期时间、脱敏账号名）保存在本机钥匙串（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，不随备份迁移），退出某个账号只删除该账号，退出全部账号清空。
4. HAR 中观察到的 `hc.sens.bda.ndmdhs.com/token` 是 POST 刷新令牌请求，本项目不调用它；登录流程调用的是 Seeds 授权服务器（`v1.api-auth.seeds.sony.com.cn`）的标准 OAuth 端点 `/user/authorize` 与 `/token`，使用用户本人在内嵌官方登录页主动输入的手机号 + 验证码，不采集或保存账号密码。`headphonesconnect://signin` 回调由 App 内 WebView 拦截，不经过系统或其他 App。
5. 登录需要可用于该应用的 Sony OAuth 客户端标识。可以在构建时配置 SonyAuthClientID，也可以在首次登录页输入已获授权的 client_id。授权成功后标识随账号保存在本机钥匙串，供自动续期。旧版本手动配置登录的用户如遇续期失败，请重新登录一次。
6. 元数据读取成功不等于已下载备份文件；本版本已实测：仅凭登录得到的 Access Token 即可调用 `GET /media_data`、`GET /media_data/{key}/meta_data`、`GET /media_data/{key}/download_url` 并下载备份文件（`/data/property` 设置类接口仍需要 `x-anon-share`，本版本不处理设置类备份）。2026 年 12 月抓包确认 Sound Connect 已把 `sl_realm_backup_file` / `yh_backup_file` 改为上传 SQLite 整库（`format_version` 4/5，与本地 `sl_main_data_repository.db` / `your_headphones.db` 对应），旧版为未加密 Realm；导入时按文件头自动识别，SQLite 沿用本地导入口径，Realm 沿用动态表解析口径，去重键包含备份键与表名。
7. 下载使用文件型下载任务（超时 180 秒），下载完成先校验状态码、大小与空文件再读取，临时文件随即删除；下载到临时目录的 Realm 副本以可写模式打开，仅用于让 Realm 在副本上完成必要的文件格式升级（例如格式版本 23），不会写回云端或 Sound Connect 本地数据库。
7. HAR 中 `/media_data/yh_visualization_backup_file/meta_data` 返回 404，因此没有作为有效接口接入。`backupfile_brir_*` 三个空间音频参数备份会在列表中出现，但当前版本不解析。

**不要为了测试接口而在 Sound Connect 中执行可能覆盖本地数据的备份或恢复操作。** 云端探测与本地 ZIP 导入是分离流程。

## 构建

要求 Xcode 26、iOS 26 SDK 和 XcodeGen。

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project SoundArchive.xcodeproj \
  -scheme SoundArchive \
  -sdk iphoneos \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO \
  build
```

## GitHub Actions

仓库内 `.github/workflows/ios.yml` 使用 `macos-26` runner，直接对仓库中的源码执行 XcodeGen 与构建。

推送到 `main` 或在指定分支手动运行构建工作流，可得到未签名的 `SoundArchive-unsigned-v0.13.4.ipa`。安装到真机还需要签名。运行 `.github/workflows/simulator-test.yml` 可在 iPhone 模拟器执行单元测试、界面巡检和端到端导入断言。

## 隐私与数据安全

- ZIP 在应用沙盒临时目录解压；SQLite 以只读模式打开。
- 保留原始 ZIP 和本机 Sound Connect 数据库。云端写入范围见上方「云端同步」。
- 本地数据保存在 SwiftData；JSON 导出由用户主动触发。
- 云端备份同步的登录会话保存在本机钥匙串中，用于跨页面保持登录与自动续期；登录页输入的手机号只在本地用于生成脱敏账号名（`138****1234`），不写入日志、不上传。云端探测页手动填写的 Access Token 仍仅保存在页面内存中。日志不输出 Token、匿名身份令牌或设置内容。
- 下载副本在临时目录解析。受文件保护的云端原件另存在 App 的「文件」目录，可能包含设备标识与使用历史，请妥善保管。
- 应用没有内置账号密码采集、第三方数据上传或隐藏遥测功能。

## 验证范围

- 模拟器使用合成协议帧、测试 ZIP、内存数据库与本机模拟的 HTTP 响应，覆盖单耳离线和重连、EQ 调节确认、报表口径、多账号与中断恢复。测试不调用真实 Sony 账号。
- 真机请分别验证双耳、左耳、右耳、放回充电盒再取出，检查连接重建后电量更新。播放音频时切换预设、调一段、切到精调、重开 App 回读。确认效果后可重置。
- 验证云端写入请先备份并选择测试账号，导入小型官方 ZIP，确认重新启动不会重复上传。切换账号检查待上传数量，再选择少量旧记录确认归属。查看原件目录并在官方 App 核对结果。
- 配件通道、耳机固件与服务端兼容性最终需由实机确认。工程中 `SonyAuthClientID` 的占位配置需要按原有登录流程配置。

协议与交互参考包括 [MDR 命令与实机数据](https://github.com/enxy0/omarchy-sony-xm5/blob/main/docs/protocol.md)、[MDR 设备支持](https://github.com/mos9527/SonyHeadphonesClient)、[Apple 耳机 EQ 调节](https://support.apple.com/guide/airpods/customize-eq-te819024i19r/27/web/27) 和 [Apple 人机界面指南](https://developer.apple.com/design/human-interface-guidelines/)。
