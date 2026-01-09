import https from 'https';
import crypto from 'crypto';
import querystring from 'querystring';
import { baseUrl } from '../lib/http.js';
import { setSession, setReturnHost, readReturnHost, createTicket, consumeTicket } from '../lib/session.js';

function mustEnv(name){
  const v = process.env[name];
  if (!v) { const e=new Error('Missing env: '+name); e.status=500; throw e; }
  return v;
}

function httpsJson(method, urlStr, headers, bodyStr){
  return new Promise((resolve,reject)=>{
    const u = new URL(urlStr);
    const opts = { method, hostname:u.hostname, path:u.pathname+(u.search||''), headers:headers||{} };
    const rq = https.request(opts, (resp)=>{
      let data=''; resp.on('data',d=>data+=d);
      resp.on('end',()=>{
        let json=null; try{ json=JSON.parse(data);}catch(e){}
        resolve({ status:resp.statusCode||0, text:data, json });
      });
    });
    rq.on('error',reject);
    if (bodyStr) rq.write(bodyStr);
    rq.end();
  });
}

function afterLoginRedirect(req, res, sess){
  const returnHost = readReturnHost(req);
  const curHost = String(req.headers['x-forwarded-host']||req.headers.host||'').split(',')[0].trim();
  if (!returnHost || returnHost === curHost){
    res.redirect('/');
    return;
  }
  const ticket = createTicket(sess, 90);
  const dest = 'https://' + returnHost + '/auth/exchange?ticket=' + encodeURIComponent(ticket) + '&to=' + encodeURIComponent('/');
  res.redirect(dest);
}

export function installOAuthRoutes(app){
  // ticket exchange to set cookie on custom domain host
  app.get('/auth/exchange', (req,res)=>{
    const ticket = String(req.query.ticket||'');
    if (!ticket) return res.status(400).send('Missing ticket');
    const sess = consumeTicket(ticket);
    if (!sess) return res.status(400).send('Bad/Expired ticket');
    setSession(res, req, sess);
    res.redirect(String(req.query.to||'/'));
  });

  // ---------- WeChat (qrconnect + snsapi_login) ----------
  app.get('/oauth/wechat/start', (req,res,next)=>{
    try{
      setReturnHost(res, req);

      const appid = mustEnv('CSS_WECHAT_CLIENT_ID');
      mustEnv('CSS_WECHAT_CLIENT_SECRET');

      const state = crypto.randomBytes(16).toString('hex');
      res.cookie ? null : null; // no-op (express cookie parser not used)
      res.append('Set-Cookie', `css_wc_state=${encodeURIComponent(state)}; Max-Age=300; Path=/; HttpOnly; SameSite=Lax`);

      const redirectUri = baseUrl(req) + '/oauth/wechat/callback';
      const url =
        'https://open.weixin.qq.com/connect/qrconnect' +
        '?appid=' + encodeURIComponent(appid) +
        '&redirect_uri=' + encodeURIComponent(redirectUri) +
        '&response_type=code' +
        '&scope=' + encodeURIComponent('snsapi_login') +
        '&state=' + encodeURIComponent(state) +
        '#wechat_redirect';

      res.redirect(url);
    }catch(e){ next(e); }
  });

  app.get('/oauth/wechat/callback', async (req,res,next)=>{
    try{
      const appid = mustEnv('CSS_WECHAT_CLIENT_ID');
      const secret = mustEnv('CSS_WECHAT_CLIENT_SECRET');

      const code = String(req.query.code||'');
      const state = String(req.query.state||'');
      if (!code) return res.status(400).send('Missing code');

      const cookie = String(req.headers.cookie||'');
      const m = cookie.match(/(?:^|;\s*)css_wc_state=([^;]+)/);
      const saved = m ? decodeURIComponent(m[1]) : '';
      if (!saved || saved !== state) return res.status(400).send('Bad state');

      const tokenUrl =
        'https://api.weixin.qq.com/sns/oauth2/access_token' +
        '?appid=' + encodeURIComponent(appid) +
        '&secret=' + encodeURIComponent(secret) +
        '&code=' + encodeURIComponent(code) +
        '&grant_type=authorization_code';

      const tokenResp = await httpsJson('GET', tokenUrl);
      const tk = tokenResp.json || {};
      if (!tk.access_token || !tk.openid) return res.status(502).send('WeChat token error: '+tokenResp.text);

      const userUrl =
        'https://api.weixin.qq.com/sns/userinfo' +
        '?access_token=' + encodeURIComponent(String(tk.access_token)) +
        '&openid=' + encodeURIComponent(String(tk.openid)) +
        '&lang=' + encodeURIComponent('en');

      const meResp = await httpsJson('GET', userUrl);
      const me = meResp.json || {};
      if (!me.openid) return res.status(502).send('WeChat userinfo error: '+meResp.text);

      const sess = { provider:'wechat', id:String(me.openid), name:String(me.nickname||'WeChatUser'), email:'', picture:String(me.headimgurl||'') };
      setSession(res, req, sess);

      // clear state
      res.append('Set-Cookie', `css_wc_state=; Max-Age=0; Path=/; HttpOnly; SameSite=Lax`);

      afterLoginRedirect(req,res,sess);
    }catch(e){ next(e); }
  });

  // 其它三家（GitHub/Google/Facebook）你已经跑通过：下一步我再给你模块化补齐同样风格。
}
