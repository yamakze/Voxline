import Foundation
import VoxlineCore

public enum BuiltinMediaResolvers {
    public static let directID = "dev.voxline.direct"

    public static let directManifest = MediaResolverManifest(
        id: directID,
        name: "Direct URL",
        version: "1.0.0",
        summary: "直接识别 MP4、MOV、M4V、M4A、MP3、WAV 静态直链及 HLS 播放列表。",
        author: "Voxline",
        hosts: ["*"]
    )

    public struct ScriptDefinition: Sendable {
        public let id: String
        public let script: String
    }

    public static let builtInScripts: [ScriptDefinition] = [
        ScriptDefinition(id: "dev.voxline.podcast", script: podcastScript),
        ScriptDefinition(id: "dev.voxline.bilibili", script: bilibiliScript),
        ScriptDefinition(id: "dev.voxline.remote-bridge", script: remoteBridgeScript)
    ]

    public static func resolveDirect(input: MediaResolverInput,
                                     httpClient: any ResolverHTTPClient) async throws -> ResolvedMediaCollection {
        guard let scheme = input.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw MediaResolverError.unsupportedScheme
        }
        var format = ResolvedMediaFormat.from(pathExtension: input.url.pathExtension)
        var finalURL = input.url
        var byteCount: Int64?
        var suggestedFileName: String?

        // Probe headers to discover redirected URL, Content-Type, filename, and byte size.
        if let probe = try? await probeHeaders(url: input.url, httpClient: httpClient) {
            finalURL = probe.url
            if let contentType = probe.headers["content-type"],
               let mimeFormat = ResolvedMediaFormat.from(mimeType: contentType) {
                format = mimeFormat
            } else if format == nil {
                format = ResolvedMediaFormat.from(pathExtension: finalURL.pathExtension)
            }
            if let lengthText = probe.headers["content-length"], let length = Int64(lengthText), length > 0 {
                byteCount = length
            }
            if let disposition = probe.headers["content-disposition"] {
                suggestedFileName = parseDispositionFilename(disposition)
            }
        }

        guard let resolvedFormat = format else {
            throw MediaResolverError.emptyResult
        }
        let rawName = suggestedFileName ?? finalURL.deletingPathExtension().lastPathComponent
        let title = rawName.isEmpty || rawName == "/" ? (finalURL.host ?? "Direct Media") : rawName
        let kind: TaskMediaKind = input.preferAudioOnly && resolvedFormat == .hls ? .audio : resolvedFormat.defaultKind
        let stream = ResolvedMediaStream(
            label: resolvedFormat.rawValue.uppercased(),
            kind: kind,
            format: resolvedFormat,
            url: finalURL,
            byteCount: byteCount
        )
        return ResolvedMediaCollection(
            resolverID: directID,
            resolverName: directManifest.name,
            title: title,
            items: [ResolvedMediaItem(title: title, streams: [stream])]
        )
    }

    private static func probeHeaders(url: URL, httpClient: any ResolverHTTPClient) async throws -> ResolverHTTPResponse {
        let head = try await httpClient.send(ResolverHTTPRequest(url: url, method: "HEAD"))
        if (200..<400).contains(head.status) { return head }
        if head.status == 405 || head.status == 403 || head.status == 501 {
            return try await httpClient.send(ResolverHTTPRequest(url: url, method: "GET", headers: ["Range": "bytes=0-0"]))
        }
        return head
    }

    private static func parseDispositionFilename(_ header: String) -> String? {
        if let starRange = header.range(of: #"filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;]+)"#, options: .regularExpression) {
            let match = String(header[starRange])
            if let eq = match.range(of: "''") {
                let raw = String(match[eq.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                return (raw.removingPercentEncoding ?? raw).deletingFileExtension
            }
        }
        if let range = header.range(of: #"filename\s*=\s*"?([^";]+)"?"#, options: .regularExpression) {
            let match = String(header[range])
            if let eq = match.firstIndex(of: "=") {
                let raw = String(match[match.index(after: eq)...]).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                return raw.deletingFileExtension
            }
        }
        return nil
    }

    // MARK: - Built-in JS Resolvers

    public static let podcastScript = #"""
    defineResolver({
      id: "dev.voxline.podcast",
      name: "Podcast / RSS",
      version: "1.0.0",
      summary: "解析标准播客 RSS Feed、Apple Podcasts 及小宇宙单集音频。",
      author: "Voxline",
      hosts: ["podcasts.apple.com", "xiaoyuzhoufm.com", "www.xiaoyuzhoufm.com", "*"],
      pathPatterns: ["\\.rss(\\?|$)", "\\.xml(\\?|$)", "/feed(/|\\?|$)", "/rss(/|\\?|$)", "/episode/"],
      async resolve(input, ctx) {
        function decodeEntities(text) {
          return String(text || "")
            .replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
            .replace(/&amp;/g, "&")
            .replace(/&lt;/g, "<")
            .replace(/&gt;/g, ">")
            .replace(/&quot;/g, "\"")
            .replace(/&#39;/g, "'")
            .replace(/<[^>]+>/g, "")
            .trim();
        }

        function inferFormat(url, mime) {
          var m = String(mime || "").toLowerCase();
          if (m.indexOf("mpeg") >= 0 || m.indexOf("mp3") >= 0) return "mp3";
          if (m.indexOf("wav") >= 0) return "wav";
          if (m.indexOf("mp4") >= 0 || m.indexOf("m4a") >= 0 || m.indexOf("aac") >= 0) return "m4a";
          if (m.indexOf("mpegurl") >= 0) return "hls";
          var clean = String(url || "").split("?")[0].toLowerCase();
          if (clean.endsWith(".mp3")) return "mp3";
          if (clean.endsWith(".wav")) return "wav";
          if (clean.endsWith(".m4a")) return "m4a";
          if (clean.endsWith(".mp4")) return "mp4";
          if (clean.endsWith(".m3u8")) return "hls";
          return "mp3";
        }

        var url = input.url;

        // Apple Podcasts -> iTunes Lookup API -> RSS feed
        var appleMatch = url.match(/podcasts\.apple\.com\/[^/]+\/podcast\/[^?]*id(\d+)/i);
        if (appleMatch) {
          var lookupRes = await ctx.fetch("https://itunes.apple.com/lookup?id=" + appleMatch[1]);
          var lookup = await lookupRes.json();
          if (!lookup.results || !lookup.results.length || !lookup.results[0].feedUrl) {
            throw new Error("未在 Apple Podcasts 找到对应的 RSS 源。");
          }
          url = lookup.results[0].feedUrl;
        }

        // Xiaoyuzhou single episode
        if (/xiaoyuzhoufm\.com\/episode\//i.test(url)) {
          var htmlRes = await ctx.fetch(url, {
            headers: { "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)" }
          });
          var html = await htmlRes.text();
          var audioMatch = html.match(/<meta[^>]+property=["']og:audio["'][^>]+content=["']([^"']+)["']/i)
            || html.match(/<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:audio["']/i);
          var titleMatch = html.match(/<meta[^>]+property=["']og:title["'][^>]+content=["']([^"']+)["']/i)
            || html.match(/<title>([\s\S]*?)<\/title>/i);
          if (!audioMatch) throw new Error("未能从小宇宙页面提取音频直链。");
          var epUrl = decodeEntities(audioMatch[1]);
          var epTitle = titleMatch ? decodeEntities(titleMatch[1]) : "Xiaoyuzhou Episode";
          var fmt = inferFormat(epUrl, "");
          return {
            title: epTitle,
            items: [{
              title: epTitle,
              streams: [{ label: fmt.toUpperCase(), kind: "audio", format: fmt, url: epUrl }]
            }]
          };
        }

        // Generic RSS / Atom XML feed
        var feedRes = await ctx.fetch(url, {
          headers: { "Accept": "application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.8" }
        });
        if (!feedRes.ok) throw new Error("RSS 请求失败，HTTP " + feedRes.status);
        var xml = await feedRes.text();
        var channelTitleMatch = xml.match(/<channel[\s\S]*?<title>([\s\S]*?)<\/title>/i);
        var feedTitle = channelTitleMatch ? decodeEntities(channelTitleMatch[1]) : "Podcast";
        var itemRegex = /<item\b[\s\S]*?<\/item>/gi;
        var items = [];
        var match;
        while ((match = itemRegex.exec(xml)) !== null && items.length < 50) {
          var block = match[0];
          var encMatch = block.match(/<enclosure\b([^>]+)\/?>/i);
          if (!encMatch) continue;
          var attrs = encMatch[1];
          var urlAttr = attrs.match(/\burl=["']([^"']+)["']/i);
          if (!urlAttr) continue;
          var typeAttr = attrs.match(/\btype=["']([^"']+)["']/i);
          var lenAttr = attrs.match(/\blength=["'](\d+)["']/i);
          var tMatch = block.match(/<title>([\s\S]*?)<\/title>/i);
          var mediaURL = decodeEntities(urlAttr[1]);
          var mime = typeAttr ? typeAttr[1] : "";
          var fmt = inferFormat(mediaURL, mime);
          var kind = mime.toLowerCase().indexOf("video/") === 0 ? "video" : "audio";
          var bytes = lenAttr ? parseInt(lenAttr[1], 10) : 0;
          items.push({
            title: tMatch ? decodeEntities(tMatch[1]) : (feedTitle + " #" + (items.length + 1)),
            streams: [{
              label: fmt.toUpperCase(),
              kind: kind,
              format: fmt,
              url: mediaURL,
              byteCount: bytes > 0 ? bytes : undefined
            }]
          });
        }
        if (!items.length) throw new Error("该链接不是包含音频附件的 RSS Feed。");
        return { title: feedTitle, items: items };
      }
    });
    """#

    public static let bilibiliScript = #"""
    defineResolver({
      id: "dev.voxline.bilibili",
      name: "Bilibili",
      version: "1.0.0",
      summary: "解析 Bilibili 视频与分 P（支持 b23.tv 短链，可选 Cookie 获取更高清晰度）。",
      author: "Voxline",
      hosts: ["bilibili.com", "*.bilibili.com", "b23.tv"],
      settings: [
        { key: "cookie", label: "Cookie", placeholder: "SESSDATA=...（可选）", secret: true, required: false }
      ],
      async resolve(input, ctx) {
        var headers = {
          "Referer": "https://www.bilibili.com/",
          "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        };
        if (ctx.settings.cookie) {
          headers["Cookie"] = ctx.settings.cookie;
        }

        var targetURL = input.url;
        if (/b23\.tv/i.test(targetURL)) {
          var redirectRes = await ctx.fetch(targetURL, { headers: headers, followRedirects: true });
          targetURL = redirectRes.url || targetURL;
        }

        var bvMatch = targetURL.match(/BV[0-9A-Za-z]{10}/);
        var avMatch = targetURL.match(/\/av(\d+)/i);
        if (!bvMatch && !avMatch) {
          throw new Error("未能从链接中识别 BV 号或 AV 号。");
        }
        var pMatch = targetURL.match(/[?&]p=(\d+)/i);
        var requestedPage = pMatch ? parseInt(pMatch[1], 10) : 0;

        var viewQuery = bvMatch ? ("bvid=" + bvMatch[0]) : ("aid=" + avMatch[1]);
        var viewRes = await ctx.fetch("https://api.bilibili.com/x/web-interface/view?" + viewQuery, { headers: headers });
        var viewJson = await viewRes.json();
        if (viewJson.code !== 0 || !viewJson.data) {
          throw new Error(viewJson.message || "获取 Bilibili 视频信息失败。");
        }
        var video = viewJson.data;
        var allPages = (video.pages && video.pages.length)
          ? video.pages
          : [{ page: 1, cid: video.cid, part: video.title }];
        var pages = requestedPage > 0
          ? allPages.filter(function(p) { return p.page === requestedPage; })
          : allPages.slice(0, 10);
        if (!pages.length) pages = [allPages[0]];

        var items = [];
        for (var i = 0; i < pages.length; i++) {
          var page = pages[i];
          var streams = [];

          // DASH audio-only stream (M4A) — small and fast for transcription
          var dashRes = await ctx.fetch(
            "https://api.bilibili.com/x/player/playurl?bvid=" + video.bvid + "&cid=" + page.cid + "&fnval=16&fourk=0",
            { headers: headers }
          );
          var dashJson = await dashRes.json();
          if (dashJson.code === 0 && dashJson.data && dashJson.data.dash && dashJson.data.dash.audio && dashJson.data.dash.audio.length) {
            var audios = dashJson.data.dash.audio.slice().sort(function(a, b) { return (b.bandwidth || 0) - (a.bandwidth || 0); });
            var bestAudio = audios[0];
            var audioUrl = bestAudio.baseUrl || bestAudio.base_url;
            if (audioUrl) {
              streams.push({
                label: "仅音频 M4A",
                kind: "audio",
                format: "m4a",
                url: audioUrl,
                headers: { "Referer": "https://www.bilibili.com/", "User-Agent": headers["User-Agent"] }
              });
            }
          }

          // Progressive muxed MP4 stream (video + audio)
          if (!input.preferAudioOnly || !streams.length) {
            var mp4Res = await ctx.fetch(
              "https://api.bilibili.com/x/player/playurl?bvid=" + video.bvid + "&cid=" + page.cid + "&qn=64&fnval=1&platform=html5&high_quality=1",
              { headers: headers }
            );
            var mp4Json = await mp4Res.json();
            if (mp4Json.code === 0 && mp4Json.data && mp4Json.data.durl && mp4Json.data.durl.length) {
              var durl = mp4Json.data.durl[0];
              if (durl.url) {
                var mp4Stream = {
                  label: "视频 MP4",
                  kind: "video",
                  format: "mp4",
                  url: durl.url,
                  headers: { "Referer": "https://www.bilibili.com/", "User-Agent": headers["User-Agent"] },
                  byteCount: durl.size || undefined
                };
                if (input.preferAudioOnly) {
                  streams.push(mp4Stream);
                } else {
                  streams.unshift(mp4Stream);
                }
              }
            }
          }

          if (streams.length) {
            var itemTitle = pages.length > 1
              ? (video.title + " - P" + page.page + (page.part ? " " + page.part : ""))
              : video.title;
            items.push({ title: itemTitle, streams: streams });
          }
        }
        if (!items.length) throw new Error("未获取到可下载的 Bilibili 音视频流。");
        return { title: video.title, items: items };
      }
    });
    """#

    public static let remoteBridgeScript = #"""
    defineResolver({
      id: "dev.voxline.remote-bridge",
      name: "远程解析服务",
      version: "1.0.0",
      summary: "对接自建 Cobalt 或兼容 JSON API 的 yt-dlp 远程解析服务，适合 YouTube、X 等站点。",
      author: "Voxline",
      hosts: ["*"],
      settings: [
        { key: "endpoint", label: "服务地址", placeholder: "http://127.0.0.1:9000", secret: false, required: true },
        { key: "apiKey", label: "API Key", placeholder: "可选，将写入 Authorization", secret: true, required: false },
        { key: "mode", label: "协议模式", placeholder: "cobalt 或 custom", secret: false, required: false, defaultValue: "cobalt" }
      ],
      async resolve(input, ctx) {
        var endpoint = String(ctx.settings.endpoint || "").trim();
        if (!endpoint) throw new Error("请先在解析器设置中填写远程服务地址。");
        var mode = String(ctx.settings.mode || "cobalt").trim().toLowerCase();
        var headers = {
          "Accept": "application/json",
          "Content-Type": "application/json"
        };
        if (ctx.settings.apiKey) {
          var key = String(ctx.settings.apiKey).trim();
          headers["Authorization"] = key.indexOf(" ") >= 0 ? key : (mode === "cobalt" ? ("Api-Key " + key) : ("Bearer " + key));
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
          if (!customRes.ok) throw new Error("远程服务返回 HTTP " + customRes.status);
          var customData = await customRes.json();
          if (customData.items || customData.streams) return customData;
          if (!customData.url) throw new Error(customData.error || "远程服务未返回有效媒体链接。");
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
                headers: customData.headers || {}
              }]
            }]
          };
        }

        // Cobalt API (POST /)
        var cobaltBody = {
          url: input.url,
          downloadMode: input.preferAudioOnly ? "audio" : "auto",
          audioFormat: "mp3",
          videoQuality: "1080",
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
          throw new Error("Cobalt 解析失败：" + code);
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
                url: data.url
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
                url: entry.url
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
        throw new Error("Cobalt 未返回可下载的媒体条目。");
      }
    });
    """#
}

private extension String {
    var deletingFileExtension: String {
        URL(fileURLWithPath: self).deletingPathExtension().lastPathComponent
    }
}
