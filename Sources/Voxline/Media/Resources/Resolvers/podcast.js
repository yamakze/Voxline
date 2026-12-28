defineResolver({
  id: "dev.voxline.podcast",
  name: "Podcast / RSS",
  version: "1.0.1",
  summary: localized("解析标准播客 RSS Feed、Apple Podcasts 及小宇宙单集音频。", "RSS, Apple Podcasts, and Xiaoyuzhou episodes."),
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

    var url = input.url;

    // Apple Podcasts -> iTunes Lookup API -> RSS feed
    var appleMatch = url.match(/podcasts\.apple\.com\/[^/]+\/podcast\/[^?]*id(\d+)/i);
    if (appleMatch) {
      var lookupRes = await ctx.fetch("https://itunes.apple.com/lookup?id=" + appleMatch[1]);
      var lookup = await lookupRes.json();
      if (!lookup.results || !lookup.results.length || !lookup.results[0].feedUrl) {
        throw new Error(localized("未在 Apple Podcasts 找到对应的 RSS 源。", "No RSS feed found in Apple Podcasts."));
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
      if (!audioMatch) throw new Error(localized("未能从小宇宙页面提取音频直链。", "No direct audio URL found on Xiaoyuzhou."));
      var epUrl = decodeEntities(audioMatch[1]);
      var epTitle = titleMatch ? decodeEntities(titleMatch[1]) : "Xiaoyuzhou Episode";
      return {
        title: epTitle,
        items: [{
          title: epTitle,
          streams: [{ kind: "audio", url: epUrl }]
        }]
      };
    }

    // Try the first 512 KiB before downloading the entire archive.
    // Never return a partial list if the prefix ends before the 50th enclosure.
    var accept = "application/rss+xml, application/xml, text/xml;q=0.9, */*;q=0.8";
    var feedRes = await ctx.fetch(url, { headers: { "Accept": accept, "Range": "bytes=0-524287" } });
    var incomplete = false;
    if (feedRes.status === 206) {
      var range = /^bytes 0-(\d+)\/(\d+)$/i.exec(feedRes.headers["content-range"] || "");
      if (range && Number(range[1]) + 1 < Number(range[2])) {
        var preview = parseFeed(await feedRes.text());
        if (preview.items.length === 50) return preview;
      }
      incomplete = !range || Number(range[1]) + 1 !== Number(range[2]);
    }
    if (incomplete || feedRes.status === 403 || feedRes.status === 416) {
      feedRes = await ctx.fetch(url, { headers: { "Accept": accept } });
    }
    if (!feedRes.ok) throw new Error(localized("RSS 请求失败，HTTP ", "RSS request failed, HTTP ") + feedRes.status);
    var feed = parseFeed(await feedRes.text());
    if (!feed.items.length) throw new Error(localized("该链接不是包含音频附件的 RSS Feed。", "This feed has no playable enclosures."));
    return feed;

    function parseFeed(xml) {
      var channelTitleMatch = xml.match(/<channel[\s\S]*?<title>([\s\S]*?)<\/title>/i);
      var feedTitle = channelTitleMatch ? decodeEntities(channelTitleMatch[1]) : "Podcast";
      var itemRegex = /<item\b[\s\S]*?<\/item>/gi;
      var items = [];
      var match;
      while (items.length < 50 && (match = itemRegex.exec(xml)) !== null) {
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
        var bytes = lenAttr ? parseInt(lenAttr[1], 10) : 0;
        items.push({
          title: tMatch ? decodeEntities(tMatch[1]) : (feedTitle + " #" + (items.length + 1)),
          streams: [{
            mimeType: mime,
            url: mediaURL,
            byteCount: bytes > 0 ? bytes : undefined
          }]
        });
      }
      return { title: feedTitle, items: items };
    }
  }
});
