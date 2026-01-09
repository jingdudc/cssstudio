(() => {
  const $ = (sel, root=document) => root.querySelector(sel);
  const $$ = (sel, root=document) => Array.from(root.querySelectorAll(sel));
  const el = (tag, props={}, children=[]) => {
    const n = document.createElement(tag);
    Object.entries(props||{}).forEach(([k,v])=>{
      if (k==="class") n.className=v;
      else if (k==="style") Object.assign(n.style, v);
      else if (k.startsWith("on") && typeof v==="function") n.addEventListener(k.slice(2), v);
      else if (v!==undefined && v!==null) n.setAttribute(k, String(v));
    });
    children.forEach(c => n.appendChild(typeof c==="string"?document.createTextNode(c):c));
    return n;
  };

  // "All languages like Google Translate" (practical superset; UI shows top 10 then expand to all)
  const ALL_LANGS = [
    ["en","English"],["zh","中文"],["es","Español"],["fr","Français"],["de","Deutsch"],["ja","日本語"],["ko","한국어"],["pt","Português"],["it","Italiano"],["ru","Русский"],
    ["ar","العربية"],["hi","हिन्दी"],["bn","বাংলা"],["tr","Türkçe"],["vi","Tiếng Việt"],["th","ไทย"],["id","Bahasa Indonesia"],["nl","Nederlands"],["sv","Svenska"],["pl","Polski"],
    ["uk","Українська"],["fa","فارسی"],["he","עברית"],["el","Ελληνικά"],["cs","Čeština"],["da","Dansk"],["fi","Suomi"],["no","Norsk"],["ro","Română"],["hu","Magyar"],
    ["ms","Bahasa Melayu"],["tl","Filipino"],["ta","தமிழ்"],["te","తెలుగు"],["mr","मराठी"],["ur","اردو"],["sw","Kiswahili"],["zu","isiZulu"],["am","አማርኛ"],["km","ខ្មែរ"],
    ["lo","ລາວ"],["my","မြန်မာ"],["si","සිංහල"],["ne","नेपाली"],["pa","ਪੰਜਾਬੀ"],["gu","ગુજરાતી"],["kn","ಕನ್ನಡ"],["ml","മലയാളം"],["or","ଓଡ଼ିଆ"],["as","অসমীয়া"],
    ["sr","Српски"],["hr","Hrvatski"],["sk","Slovenčina"],["sl","Slovenščina"],["bg","Български"],["lt","Lietuvių"],["lv","Latviešu"],["et","Eesti"],["is","Íslenska"],["ga","Gaeilge"],
    ["af","Afrikaans"],["sq","Shqip"],["hy","Հայերեն"],["az","Azərbaycanca"],["eu","Euskara"],["be","Беларуская"],["ca","Català"],["ceb","Cebuano"],["ny","Chichewa"],["co","Corsu"],
    ["eo","Esperanto"],["fy","Frysk"],["gl","Galego"],["ka","ქართული"],["ht","Kreyòl"],["ha","Hausa"],["haw","ʻŌlelo Hawaiʻi"],["ig","Igbo"],["jw","Jawa"],["kk","Қазақша"],
    ["ku","Kurdî"],["ky","Кыргызча"],["la","Latina"],["lb","Lëtzebuergesch"],["mg","Malagasy"],["mi","Māori"],["mk","Македонски"],["mn","Монгол"],["mt","Malti"],["ps","پښتو"],
    ["sm","Samoa"],["sn","Shona"],["so","Soomaali"],["st","Sesotho"],["su","Sunda"],["tg","Тоҷикӣ"],["tk","Türkmen"],["tt","Татар"],["ug","ئۇيغۇرچە"],["uz","O‘zbek"],
    ["xh","isiXhosa"],["yi","ייִדיש"],["yo","Yorùbá"]
  ];
  const TOP10 = new Set(ALL_LANGS.slice(0,10).map(x=>x[0]));

  const I18N = {
    en: {
      login:"Login", logout:"Log out",
      lyric:"Lyric Builder", settings:"Settings", advanced:"Advanced",
      integrations:"Integrations", subscribe:"Subscribe", feedback:"Feedback",
      works:"Works", feed:"For You / Feed", listen:"Listen", watch:"Watch",
      export:"Export", copy:"Copy", more:"More", less:"Less", save:"Save",
      anonHint:"Click anywhere to show menu", wakeHint:"Say “CSS” or click CSS to create",
      create:"Create", capture:"Capture", seconds:"seconds",
      email:"Email", send:"Send", message:"Message",
      micStart:"Start Mic", micOn:"Mic On", micOff:"Mic Off",
      voiceTip:"iOS Safari requires a user gesture to start mic. Use buttons."
    },
    zh: {
      login:"登录", logout:"退出",
      lyric:"京典歌词工坊", settings:"设置", advanced:"高级设置",
      integrations:"接口扩展", subscribe:"订阅", feedback:"反馈",
      works:"作品中心", feed:"为你推荐 / 动态", listen:"听 / 音频", watch:"看 / 视频",
      export:"导出", copy:"复制", more:"更多", less:"收起", save:"保存",
      anonHint:"点击任意位置显示菜单", wakeHint:"说出“CSS”或点击 CSS 生成",
      create:"生成", capture:"截取", seconds:"秒",
      email:"邮箱", send:"提交", message:"留言",
      micStart:"启动麦克风", micOn:"麦克风已开", micOff:"麦克风未开",
      voiceTip:"Safari 必须点击后才能启用语音。请先点按钮启动。"
    }
  };

  window.CSSUI = { $, $$, el, ALL_LANGS, TOP10, I18N };
})();
