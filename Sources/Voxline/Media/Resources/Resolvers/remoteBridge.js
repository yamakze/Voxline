defineResolver({
  id: "dev.voxline.remote-bridge",
  name: localized("远程解析服务", "Remote Bridge"),
  version: "1.1.0",
  summary: localized("对接自建 Cobalt 或兼容 JSON API 的 yt-dlp 远程解析服务，适合 YouTube、X 等站点。", "Use a self-hosted Cobalt or compatible yt-dlp JSON endpoint."),
  author: "Voxline",
  hosts: ["*"],
  settings: [
    { key: "endpoint", label: localized("服务地址", "Endpoint"), placeholder: "http://127.0.0.1:9000", secret: false, required: true },
    { key: "apiKey", label: "API Key", placeholder: localized("可选，将写入 Authorization", "Optional Authorization header"), secret: true, required: false },
    { key: "videoQuality", label: localized("Cobalt 视频画质", "Cobalt video quality"), placeholder: "max / 2160 / 1440 / 1080 / 720 / 480 / 360", defaultValue: "max" },
    { key: "mode", label: localized("协议模式", "Protocol"), placeholder: localized("cobalt 或 custom", "cobalt or custom"), secret: false, required: false, defaultValue: "cobalt" }
  ],
  async resolve(input, ctx) {
    var endpoint = String(ctx.settings.endpoint || "").trim();
    if (!endpoint) throw new Error(localized("请先在解析器设置中填写远程服务地址。", "Configure the resolver endpoint first."));
    var mode = String(ctx.settings.mode || "cobalt").trim().toLowerCase();
    var headers = {
      "Accept": "application/json",
      "Content-Type": "application/json"
    };
    if (ctx.settings.apiKey) {
      var key = String(ctx.settings.apiKey).trim();
      headers["Authorization"] = key.indexOf(" ") >= 0 ? key : (mode === "cobalt" ? ("Api-Key " + key) : ("Bearer " + key));
    }

    // Approximate sizes cannot be used to validate byte ranges.
    function byteCount(entry) {
      var size = entry.byteCount || entry.filesize;
      return Number.isSafeInteger(size) && size > 0 ? size : undefined;
    }

    function guessFormat(url, fallback) {
      var clean = String(url || "").split("?")[0].toLowerCase();
      var exts = ["mp4", "mov", "m4v", "m4a", "mp3", "wav"];
      for (var i = 0; i < exts.length; i++) {
        if (clean.endsWith("." + exts[i])) return exts[i];
      }
      if (clean.endsWith(".m3u8")) return "hls";
      return fallback;
    }

    if (mode === "custom") {
      var customRes = await ctx.fetch(endpoint, {
        method: "POST",
        headers: headers,
        body: JSON.stringify({ url: input.url, preferAudioOnly: !!input.preferAudioOnly })
      });
      if (!customRes.ok) throw new Error(localized("远程服务返回 HTTP ", "Remote service returned HTTP ") + customRes.status);
      var customData = await customRes.json();
      if (customData.items || customData.streams) return customData;
      if (!customData.url) throw new Error(customData.error || localized("远程服务未返回有效媒体链接。", "Missing remote media URL."));
      var cFormat = customData.format || guessFormat(customData.url, input.preferAudioOnly ? "m4a" : "mp4");
      var cTitle = customData.title || customData.filename || "Remote Media";
      return {
        title: cTitle,
        items: [{
          title: cTitle,
          streams: [{
            label: cFormat.toUpperCase(),
            kind: customData.kind || (input.preferAudioOnly ? "audio" : "video"),
            format: cFormat,
            url: customData.url,
            byteCount: byteCount(customData),
            headers: customData.headers || {}
          }]
        }]
      };
    }

    // Cobalt API (POST /)
    var quality = String(ctx.settings.videoQuality || "max").trim();
    if (!/^(max|2160|1440|1080|720|480|360)$/.test(quality)) {
      throw new Error(localized("不支持的 Cobalt 视频画质：", "Unsupported Cobalt video quality: ") + quality);
    }
    var cobaltBody = {
      url: input.url,
      downloadMode: input.preferAudioOnly ? "audio" : "auto",
      audioFormat: "mp3",
      videoQuality: quality,
      youtubeVideoCodec: "h264"
    };
    var res = await ctx.fetch(endpoint, {
      method: "POST",
      headers: headers,
      body: JSON.stringify(cobaltBody)
    });
    var data = await res.json();
    if (!res.ok || data.status === "error") {
      var code = data.error && data.error.code ? data.error.code : ("HTTP " + res.status);
      throw new Error(localized("Cobalt 解析失败：", "Cobalt error: ") + code);
    }
    if ((data.status === "tunnel" || data.status === "redirect") && data.url) {
      var filename = data.filename || "Remote Media";
      var fmt = guessFormat(filename, guessFormat(data.url, input.preferAudioOnly ? "mp3" : "mp4"));
      var title = filename.replace(/\.[^.]+$/, "");
      return {
        title: title,
        items: [{
          title: title,
          streams: [{
            label: fmt.toUpperCase(),
            kind: input.preferAudioOnly ? "audio" : (fmt === "mp3" || fmt === "m4a" || fmt === "wav" ? "audio" : "video"),
            format: fmt,
            url: data.url,
            byteCount: byteCount(data)
          }]
        }]
      };
    }
    if (data.status === "picker" && data.picker && data.picker.length) {
      var items = [];
      for (var j = 0; j < data.picker.length; j++) {
        var entry = data.picker[j];
        if (!entry.url) continue;
        var entryFmt = guessFormat(entry.url, entry.type === "audio" ? "mp3" : "mp4");
        items.push({
          title: "Media #" + (j + 1),
          streams: [{
            label: entryFmt.toUpperCase(),
            kind: entry.type === "audio" ? "audio" : "video",
            format: entryFmt,
            url: entry.url,
            byteCount: byteCount(entry)
          }]
        });
      }
      if (data.audio) {
        var audioFmt = guessFormat(data.audio, "mp3");
        items.push({
          title: "Audio",
          streams: [{ label: audioFmt.toUpperCase(), kind: "audio", format: audioFmt, url: data.audio }]
        });
      }
      if (items.length) return { title: "Remote Media", items: items };
    }
    throw new Error(localized("Cobalt 未返回可下载的媒体条目。", "Cobalt returned no downloadable media."));
  }
});
