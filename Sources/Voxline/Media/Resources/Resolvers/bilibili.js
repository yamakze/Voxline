defineResolver({
  id: "dev.voxline.bilibili",
  name: "Bilibili",
  version: "1.0.0",
  summary: localized("解析 Bilibili 视频与分 P（支持 b23.tv 短链，可选 Cookie 获取更高清晰度）。", "Videos and parts, including b23.tv links. An optional cookie enables captions and additional quality options."),
  author: "Voxline",
  hosts: ["bilibili.com", "*.bilibili.com", "b23.tv"],
  settings: [
    { key: "cookie", label: "Cookie", placeholder: localized("SESSDATA=...（可选）", "SESSDATA=... (optional)"), secret: true, required: false }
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
    if (/^https?:\/\/b23\.tv\//i.test(targetURL)) {
      var redirectRes = await ctx.fetch(targetURL, { followRedirects: true });
      targetURL = redirectRes.url || targetURL;
    }

    var bvMatch = targetURL.match(/BV[0-9A-Za-z]{10}/);
    var avMatch = targetURL.match(/\/av(\d+)/i);
    if (!bvMatch && !avMatch) {
      throw new Error(localized("未能从链接中识别 BV 号或 AV 号。", "No BV or AV identifier in this URL."));
    }
    var pMatch = targetURL.match(/[?&]p=(\d+)/i);
    var requestedPage = pMatch ? parseInt(pMatch[1], 10) : 0;

    var viewQuery = bvMatch ? ("bvid=" + bvMatch[0]) : ("aid=" + avMatch[1]);
    var viewRes = await ctx.fetch("https://api.bilibili.com/x/web-interface/view?" + viewQuery, { headers: headers });
    var viewJson = await viewRes.json();
    if (viewJson.code !== 0 || !viewJson.data) {
      throw new Error(viewJson.message || localized("获取 Bilibili 视频信息失败。", "Could not load video information."));
    }
    var video = viewJson.data;
    var allPages = (video.pages && video.pages.length)
      ? video.pages
      : [{ page: 1, cid: video.cid, part: video.title }];
    var pages = requestedPage > 0
      ? allPages.filter(function(p) { return p.page === requestedPage; })
      : allPages;
    if (!pages.length || (pMatch && !requestedPage)) throw new Error("Invalid part: " + requestedPage);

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
            label: localized("仅音频 M4A", "M4A audio"),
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
          if (mp4Json.data.durl.length !== 1) throw new Error("Segmented MP4 is unsupported: P" + page.page);
          var durl = mp4Json.data.durl[0];
          if (durl.url) {
            var mp4Stream = {
              label: localized("视频 MP4", "MP4 video"),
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
        const subtitles = [];
        if (ctx.settings.cookie) {
          const response = await ctx.fetch(
            "https://api.bilibili.com/x/player/wbi/v2?bvid=" + video.bvid + "&cid=" + page.cid, { headers }
          );
          if (response.ok) {
            const info = await response.json();
            for (const track of info.data?.subtitle?.subtitles || []) {
              if (!track.subtitle_url) continue;
              const url = track.subtitle_url.replace(/^\/\//, "https://");
              subtitles.push({ label: track.lan_doc || track.lan, language: track.lan, format: "bcc", url });
            }
          }
        }
        items.push({ title: itemTitle, streams, subtitles });
      }
    }
    if (!items.length) throw new Error(localized("未获取到可下载的 Bilibili 音视频流。", "No downloadable streams found."));
    return { title: video.title, items: items };
  }
});
