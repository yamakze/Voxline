defineResolver({
  id: "dev.voxline.bilibili",
  name: "Bilibili",
  version: "1.1.0",
  summary: localized("解析 Bilibili 视频与分 P（支持 b23.tv 短链，可选 Cookie 获取更高清晰度与字幕）。", "Videos and parts, including b23.tv links. An optional cookie enables captions and additional quality options."),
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
    var maxPages = 20;
    var pages = requestedPage > 0
      ? allPages.filter(function(p) { return p.page === requestedPage; })
      : allPages.slice(0, maxPages);
    if (!pages.length || (pMatch && !requestedPage)) {
      throw new Error(localized("分集编号无效：P", "Invalid part: P") + requestedPage);
    }

    async function resolvePage(page) {
      var streams = [];
      var dashPromise = ctx.fetch(
        "https://api.bilibili.com/x/player/playurl?bvid=" + video.bvid + "&cid=" + page.cid + "&fnval=16&fourk=1",
        { headers: headers }
      ).then(function(r) { return r.json(); });

      var mp4Promise = input.preferAudioOnly
        ? Promise.resolve(null)
        : ctx.fetch(
            "https://api.bilibili.com/x/player/playurl?bvid=" + video.bvid + "&cid=" + page.cid + "&qn=64&fnval=1&platform=html5&high_quality=1",
            { headers: headers }
          ).then(function(r) { return r.json(); });

      var subPromise = ctx.settings.cookie
        ? ctx.fetch(
            "https://api.bilibili.com/x/player/wbi/v2?bvid=" + video.bvid + "&cid=" + page.cid,
            { headers: headers }
          ).then(function(r) { return r.ok ? r.json() : null; })
        : Promise.resolve(null);

      var settled = await Promise.all([dashPromise, mp4Promise, subPromise]);
      var dashJson = settled[0];
      var mp4Json = settled[1];
      var subJson = settled[2];

      if (dashJson && dashJson.code === 0 && dashJson.data && dashJson.data.dash && dashJson.data.dash.audio && dashJson.data.dash.audio.length) {
        var audios = dashJson.data.dash.audio.filter(function(a) { return !a.codecs || /^mp4a/i.test(a.codecs); }).sort(function(a, b) { return (b.bandwidth || 0) - (a.bandwidth || 0); });
        var audioUrl = audios.length && (audios[0].baseUrl || audios[0].base_url);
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

      if (!streams.length && input.preferAudioOnly) {
        mp4Json = await ctx.fetch(
          "https://api.bilibili.com/x/player/playurl?bvid=" + video.bvid + "&cid=" + page.cid + "&qn=64&fnval=1&platform=html5&high_quality=1",
          { headers: headers }
        ).then(function(r) { return r.json(); });
      }

      // Skip segmented MP4 (durl.length > 1) rather than discarding an already-valid DASH audio stream.
      if (mp4Json && mp4Json.code === 0 && mp4Json.data && mp4Json.data.durl && mp4Json.data.durl.length === 1) {
        var durl = mp4Json.data.durl[0];
        if (durl.url) {
          var qualityIndex = (mp4Json.data.accept_quality || []).indexOf(mp4Json.data.quality);
          var mp4Quality = (mp4Json.data.accept_description || [])[qualityIndex];
          var mp4Stream = {
            label: mp4Quality ? mp4Quality + " · MP4" : localized("视频 MP4", "MP4 video"),
            kind: "video",
            format: "mp4",
            url: durl.url,
            headers: { "Referer": "https://www.bilibili.com/", "User-Agent": headers["User-Agent"] },
            byteCount: durl.size || undefined
          };
          if (input.preferAudioOnly) { streams.push(mp4Stream); } else { streams.unshift(mp4Stream); }
        }
      }

      // Only expose video tracks that can be remuxed with the selected AAC stream.
      if (!input.preferAudioOnly && audioUrl) {
        var tracks = (dashJson.data.dash.video || []).filter(function(v) {
          return (v.baseUrl || v.base_url) && v.height > 0 && /^(avc1|hev1|hvc1)/i.test(v.codecs);
        }).sort(function(a, b) {
          return b.height - a.height || (b.bandwidth || 0) - (a.bandwidth || 0);
        });
        var seen = {};
        var variants = [];
        for (var i = 0; i < tracks.length; i++) {
          var v = tracks[i];
          var key = v.id || v.height;
          if (seen[key]) continue;
          seen[key] = true;
          var quality = (dashJson.data.support_formats || []).find(function(f) { return f.quality === v.id; });
          variants.push({
            label: (quality && quality.new_description || (v.height + "p")) + " · " + (/^avc1/i.test(v.codecs) ? "H.264" : "HEVC"),
            kind: "video", format: "mp4", url: v.baseUrl || v.base_url, audioURL: audioUrl,
            headers: { "Referer": headers["Referer"], "User-Agent": headers["User-Agent"] }
          });
        }
        if (variants.length && mp4Stream && mp4Json.data.quality >= tracks[0].id) {
          variants.unshift(streams.shift());
        }
        streams = variants.concat(streams);
      }
      if (!streams.length) return null;
      var subtitles = [];
      var rawSubs = (subJson && subJson.data && subJson.data.subtitle && subJson.data.subtitle.subtitles) || [];
      for (var s = 0; s < rawSubs.length; s++) {
        var track = rawSubs[s];
        if (!track.subtitle_url) continue;
        subtitles.push({
          label: track.lan_doc || track.lan,
          language: track.lan,
          format: "srt",
          url: track.subtitle_url.replace(/^\/\//, "https://"),
          transform: true
        });
      }
      var itemTitle = pages.length > 1
        ? (video.title + " - P" + page.page + (page.part ? " " + page.part : ""))
        : video.title;
      return { title: itemTitle, streams: streams, subtitles: subtitles };
    }

    // Keep five parts in flight without making subsequent parts wait for the slowest in a batch.
    var next = 0;
    var results = new Array(pages.length);
    async function worker() {
      while (next < pages.length) {
        var index = next++;
        results[index] = await resolvePage(pages[index]);
      }
    }
    await Promise.all(pages.slice(0, 5).map(worker));
    var items = results.filter(Boolean);
    if (!items.length) throw new Error(localized("未获取到可下载的 Bilibili 音视频流。", "No downloadable streams found."));
    var collectionTitle = requestedPage === 0 && allPages.length > maxPages
      ? (video.title + localized("（仅展示前 " + maxPages + " / 共 " + allPages.length + " 集，可加 ?p=N 指定）", " (first " + maxPages + " of " + allPages.length + "; add ?p=N)"))
      : video.title;
    return { title: collectionTitle, items: items };
  },
  async resolveSubtitle(subtitle, ctx) {
    function formatTime(seconds) {
      var total = Math.max(0, Math.round(seconds * 1000));
      var ms = total % 1000;
      total = (total - ms) / 1000;
      var s = total % 60;
      total = (total - s) / 60;
      var m = total % 60;
      var h = (total - m) / 60;
      function pad(n, width) {
        var str = String(n);
        while (str.length < width) str = "0" + str;
        return str;
      }
      return pad(h, 2) + ":" + pad(m, 2) + ":" + pad(s, 2) + "," + pad(ms, 3);
    }

    var res = await ctx.fetch(subtitle.url, { headers: subtitle.headers || {} });
    if (!res.ok) throw new Error(localized("字幕下载失败，HTTP ", "Subtitle download failed, HTTP ") + res.status);
    var data = await res.json();
    var body = (data && data.body) || [];
    var blocks = [];
    for (var i = 0; i < body.length; i++) {
      var line = body[i];
      var text = String(line.content || "").trim();
      if (!text || typeof line.from !== "number" || typeof line.to !== "number" || line.to <= line.from) continue;
      blocks.push((blocks.length + 1) + "\n" + formatTime(line.from) + " --> " + formatTime(line.to) + "\n" + text);
    }
    if (!blocks.length) throw new Error(localized("字幕内容为空。", "Subtitle payload is empty."));
    return blocks.join("\n\n");
  }
});
