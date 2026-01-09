const $ = (id)=>document.getElementById(id);

async function jget(url){
  const r = await fetch(url, { credentials:'include' });
  const j = await r.json().catch(()=>null);
  return { ok:r.ok, status:r.status, json:j };
}

function show(el){ el.classList.remove('hidden'); }
function hide(el){ el.classList.add('hidden'); }

function setFlag(code){
  const f = $('langFlag');
  f.dataset.code = (code==='zh'?'zh':'en');
}

function buildLangMenu(cur){
  const menu = $('langMenu');
  const langs = [
    { code:'en', label:'English', k:'EN' },
    { code:'zh', label:'中文', k:'ZH' },
  ];
  menu.innerHTML = langs.map(x=>(
    `<button class="mi" data-lang="${x.code}" role="menuitem">
      <span>${x.code==='en'?'🇺🇸':'🇨🇳'} ${x.label}</span><span class="k">${x.k}</span>
    </button>`
  )).join('');

  menu.querySelectorAll('[data-lang]').forEach(btn=>{
    btn.addEventListener('click', ()=>{
      const c = btn.getAttribute('data-lang');
      localStorage.setItem('uiLanguage', c);
      applyLang(c);
      hide(menu);
      $('langBtn').setAttribute('aria-expanded','false');
    });
  });
}

function applyLang(code){
  const c = (code==='zh'?'zh':'en');
  $('langLabel').textContent = (c==='zh'?'ZH':'EN');
  setFlag(c);
  // 先最小 i18n：后续接 /public/i18n/*.json 全量
  $('tagline').textContent = (c==='zh') ? '轻声说“CSS”，见证奇迹。' : 'Speak “CSS”, witness the miracle.';
}

function toggleMenu(btn, menu){
  const open = !menu.classList.contains('hidden');
  if (open){
    hide(menu); btn.setAttribute('aria-expanded','false');
  }else{
    show(menu); btn.setAttribute('aria-expanded','true');
  }
}

// auth menu
function buildAuthMenu(loggedIn, user){
  const menu = $('authMenu');

  if (!loggedIn){
    menu.innerHTML = [
      `<a class="mi" href="/oauth/wechat/start" role="menuitem"><span>💬 WeChat</span><span class="k">→</span></a>`,
      `<div class="sep"></div>`,
      `<div class="mi" role="menuitem"><span>More providers</span><span class="k">Soon</span></div>`
    ].join('');
    return;
  }

  const name = user?.name || 'User';
  menu.innerHTML = [
    `<a class="mi" href="/panels/profile/index.html" role="menuitem"><span>Profile</span><span class="k">↗</span></a>`,
    `<a class="mi" href="/panels/feed/index.html" role="menuitem"><span>Feed</span><span class="k">↗</span></a>`,
    `<a class="mi" href="/panels/listen/index.html" role="menuitem"><span>Listen</span><span class="k">↗</span></a>`,
    `<a class="mi" href="/panels/watch/index.html" role="menuitem"><span>Watch</span><span class="k">↗</span></a>`,
    `<a class="mi" href="/panels/status/index.html" role="menuitem"><span>Status</span><span class="k">↗</span></a>`,
    `<a class="mi" href="/panels/settings/index.html" role="menuitem"><span>Settings</span><span class="k">↗</span></a>`,
    `<div class="sep"></div>`,
    `<button class="mi" id="btnLogout" role="menuitem"><span>Logout</span><span class="k">×</span></button>`
  ].join('');

  menu.querySelector('#btnLogout')?.addEventListener('click', async ()=>{
    await fetch('/api/logout', { method:'POST', credentials:'include' }).catch(()=>{});
    location.href = '/';
  });

  $('authLabel').textContent = name;
  $('brandCenter').classList.remove('hidden');
}

async function boot(){
  // lang
  const savedLang = localStorage.getItem('uiLanguage') || 'en';
  applyLang(savedLang);
  buildLangMenu(savedLang);

  $('langBtn').addEventListener('click', ()=>toggleMenu($('langBtn'), $('langMenu')));
  $('authBtn').addEventListener('click', ()=>toggleMenu($('authBtn'), $('authMenu')));

  // close on outside click
  window.addEventListener('click', (e)=>{
    const t = e.target;
    const langInside = $('langBtn').contains(t) || $('langMenu').contains(t);
    const authInside = $('authBtn').contains(t) || $('authMenu').contains(t);
    if (!langInside){ hide($('langMenu')); $('langBtn').setAttribute('aria-expanded','false'); }
    if (!authInside){ hide($('authMenu')); $('authBtn').setAttribute('aria-expanded','false'); }
  });

  // me
  const me = await jget('/api/me');
  if (me.ok && me.json?.loggedIn){
    buildAuthMenu(true, me.json.user);
  }else{
    $('brandCenter').classList.add('hidden');
    $('authLabel').textContent = (savedLang==='zh'?'登录':'Login');
    buildAuthMenu(false, null);
  }
}

boot();
