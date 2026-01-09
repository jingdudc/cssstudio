export function parseCookies(req){
  const header = req.headers.cookie || '';
  const out = {};
  header.split(/;\s*/).filter(Boolean).forEach(kv=>{
    const i = kv.indexOf('=');
    const k = decodeURIComponent(i>=0 ? kv.slice(0,i) : kv);
    const v = decodeURIComponent(i>=0 ? kv.slice(i+1) : '');
    out[k]=v;
  });
  return out;
}

export function isHttps(req){
  const xf = String(req.headers['x-forwarded-proto']||'');
  if (xf) return xf.split(',')[0].trim()==='https';
  const proto = String(req.protocol||'');
  return proto==='https';
}

export function setCookie(res, name, value, opts){
  opts = opts || {};
  const parts = [encodeURIComponent(name)+'='+encodeURIComponent(value)];
  if (opts.maxAge!=null) parts.push('Max-Age='+String(opts.maxAge));
  if (opts.httpOnly) parts.push('HttpOnly');
  if (opts.secure) parts.push('Secure');
  if (opts.sameSite) parts.push('SameSite='+opts.sameSite);
  parts.push('Path='+(opts.path||'/'));
  res.append('Set-Cookie', parts.join('; '));
}

export function clearCookie(res, name, req){
  setCookie(res, name, '', { httpOnly:true, secure:isHttps(req), sameSite:'Lax', maxAge:0 });
}

export function getHost(req){
  return String((req.headers['x-forwarded-host']||req.headers.host||'')).split(',')[0].trim();
}

export function baseUrl(req){
  const host = getHost(req);
  const h = host.toLowerCase();
  if (h.includes('127.0.0.1') || h.includes('localhost')) return 'http://'+host;

  // 生产域强制 https；自定义域也默认 https（Cloudflare）
  return 'https://'+host;
}
