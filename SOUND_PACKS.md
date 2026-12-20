# OpenTS sound packs / 音效包

Open **Settings → Sounds** to choose a pack, preview clips or change the sound volume. Use the switch beside a section heading to silence the entire group, including previews. Turn it back on to restore your individual choices. Switches and volume are local preferences. They are independent of the pack and never included in an export.

在「设置 → 音效」选择音效包，逐项试听和开关提示音。关闭分组标题旁的开关会暂停整组提示音和试听，再打开时恢复各项原来的选择。音效音量独立于通话音量。更换包保留本机开关和音量，导出也不会带上这些偏好。Mac、iPhone、iPad 和 Android 可以互相交换同一种文件。

The sound volume slider runs from 0% (silent) to 200%. The center mark is 100%, the default level. Above 100%, OpenTS boosts each clip by up to 6 dB, reducing the gain if its peaks would clip. This affects previews and sound effects, including intercom cues. Voice playback and exported audio stay unchanged.

音效音量可调范围为 0%～200%。0% 为静音，中点 100% 为默认原音量。超过 100% 时，OpenTS 会根据每段音效的峰值限制增益，最高约 +6 dB，避免单段音效放大后失真。该设置适用于试听和所有音效，包括对讲提示音。通话人声和导出的音频文件保持原样。

While connected, pokes and incoming chat messages use the selected pack in the foreground and background. Pokes are on by default and limited to one sound per connection every two seconds. Private, room and server message sounds are opt-in. System notification settings control background alerts separately.

保持连接时，前后台收到的戳一戳和聊天消息都使用当前音效包。戳一戳默认开启，每个连接两秒内最多响一次。私聊、房间和服务器消息音效默认关闭，可在「音效 → 消息」中分别开启。后台通知卡片由系统通知设置单独控制。

## Create a pack / 制作音效包

Start by exporting a built-in pack, or put this UTF-8 `manifest.json` alongside a WAV file named `chime.wav`. Zip both files and rename the archive to `Chime.otspack`.

可以从内置包导出后修改。最小示例只需把以下内容保存为 UTF-8 的 `manifest.json`，和 `chime.wav` 一起压缩为 ZIP，文件名改成 `Chime.otspack`。

```json
{
  "formatVersion": 1,
  "name": "Chime",
  "sounds": {
    "server.connected": "chime.wav"
  }
}
```

- Use one manifest per archive, a display name of 1–100 characters and at least one recognized event. Use relative paths such as `sounds/hello.wav`. Omitted events use OpenTS defaults. Multiple events may use one WAV.
- 每包只放一个清单，名称为 1–100 个字符。至少指定下列一个事件，文件路径相对于清单。可重复使用同一文件。省略的事件回退到默认音效。请勿引用包外文件。
- Use mono or stereo WAV at 8–192 kHz, up to 10 seconds per clip. For best results use mono 24 kHz PCM16, the format used after import. Keep transmit and receive cues short so speech stays clear.
- WAV 限单声道或双声道，采样率 8–192 kHz，单段最长 10 秒。导入时统一转为单声道 24 kHz PCM16。建议对讲提示音尽量短，以免遮住人声。
- Limits / 限制 — 32 MiB compressed and uncompressed / 压缩前后均不超过 32 MiB，最多 1024 项，清单不超过 128 KiB。

| Event / 事件 | Keys / 标识符（区分大小写） |
| --- | --- |
| Connect, disconnect, lost, reconnected / 连接、断开、掉线、重连 | `server.connected`, `server.disconnected`, `server.lost`, `server.reconnected` |
| Change room, member joined or left / 切换房间、成员加入或离开 | `room.changed`, `room.joined`, `room.left` |
| Microphone / 闭麦、开麦 | `mic.muted`, `mic.unmuted` |
| Output / 静音、取消静音 | `speaker.muted`, `speaker.unmuted` |
| Messages and poke / 私聊、房间、服务器消息和戳一戳 | `message.private`, `message.room`, `message.server`, `poke` |
| Intercom / 开始发送、结束发送、接收结束、发送失败 | `intercom.start`, `intercom.end`, `intercom.receiveEnd`, `intercom.failed` |
| Moved, kicked, permission denied / 被移动、被踢、权限不足 | `self.moved`, `self.kicked`, `permission.denied` |

## TeamSpeak 3

Import a ZIP or `.ts3_soundpack` containing one UTF-8 `settings.ini` and its WAV files. On macOS, OpenTS also offers packs from the standard TeamSpeak 3 installation. The importer reads static `play("file.wav")` mappings from `[soundfiles]` and uses the neutral variant for `${clientType}`. Scripts, dynamic speech and references outside the pack are skipped. Export produces an OpenTS pack with the supported clips. Only share audio you have permission to redistribute.

导入 ZIP 或 `.ts3_soundpack` 时，请保证包内只有一套 UTF-8 的 `settings.ini` 和对应 WAV。Mac 也可从标准安装位置选择 TS3 音效包。导入器读取 `[soundfiles]` 下静态的 `play("file.wav")`，遇到 `${clientType}` 时使用 neutral。脚本、动态语音、跨包引用不执行。导出为只包含已支持声音的 OpenTS 包。请仅分享有权分发的音频。

## Built-in audio / 内置声音

TS3 Classic and Chinese Voice use original offline renders made with [Kokoro-82M](https://huggingface.co/hexgrad/Kokoro-82M) via sherpa-onnx (af_sarah and zf_xiaoxiao). Radio and Minimal use synthesized tones. The short receive tail in Minimal comes from OpenTS. No TeamSpeak recordings or speech models are bundled.

「TS3 经典」为英文合成播报，与界面语言无关。「中文语音」也在构建前合成。手台和极简使用合成提示音。应用不含 TeamSpeak 原版录音或语音模型。
