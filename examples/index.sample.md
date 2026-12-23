# 本机档案 2026-01-01 09:00

示例：Windows 11 家庭版 / 8C16T / 16GB / GeForce RTX 3060 12G / 扫于 09:00:00 用时 5.2s
明细 index.json｜选型 manual.md｜使用规则 SKILL.md｜复核：Get-Command <名>

- 视频转码剪辑：ffmpeg 7.1(不在PATH) ffprobe 7.1(不在PATH)
- 图片批量处理：pillow 11.0.0(pip)
- OCR 文字识别：tesseract 5.4.0
- 文档转换 PDF/Office：pandoc 3.5、python-docx 1.1.2(pip)
- 压缩解压：7z 24.09
- 下载抓取：curl 8.10.1、Invoke-WebRequest
- 音视频转写：无 → pip install faster-whisper（ffmpeg 用绝对路径）
- 文本处理：rg 14.1.0、jq 1.7.1
- 开发运行时：python 3.12.7、node 22.9.0、git 2.47.0、dotnet 8.0.404
- 系统清理卸载：winget 1.9.25200、Get-Package
- 网络诊断：ping、curl 8.10.1
- 数据库：sqlite3 3.46.1
- 本地 AI 模型：torch 2.5.0(pip)

运行：pwsh 7.4.6｜计数：PATH可执行 412（18 目录，注册表）/ 软件 63 / winget 41 / pip 27 / npm 3 / uv 0
另有 6 目录/9 命令仅 Codex 会话可用（类别标 仅会话）
环境：代理 127.0.0.1:7890；Python …\Python312\python.exe
装了但不在PATH：ffmpeg* ffprobe* tesseract（多份取首选 ffmpeg→bin ffprobe→bin）

注意：
- dotnet 只有运行时、没有 SDK：跑现成程序和脚本可以，dotnet build/new 用不了
