(function(){
  var A = {device_id:'__DEVICE_ID__', idfv:'__DEVICE_ID__', udid:'__DEVICE_ID__',
           ts:__TS__, sign:'__SIGN__'};
  window.__SMIOS_APP_AUTH__ = A;
  window.__SMIOS_SET_APP_AUTH__ = function(a){ if(!a||!a.device_id) return;
     window.__SMIOS_APP_AUTH__=a;
     try{ localStorage.setItem('smios_device_id', a.device_id);
          localStorage.setItem('smios_idfv', a.idfv||a.device_id);
          localStorage.setItem('xy_idfv', a.idfv||a.device_id); }catch(e){} };
  try{ localStorage.setItem('smios_device_id', A.device_id);
       localStorage.setItem('smios_idfv', A.idfv);
       localStorage.setItem('xy_idfv', A.idfv); }catch(e){}
  function sameApi(u){ try{ var p=new URL(String(u||''), location.href);
     return p.pathname.indexOf('/api/')===0 && (p.host===location.host); }catch(e){ return false; } }
  var of=window.fetch; window.fetch=function(i,o){
     var u=(typeof i==='string')?i:(i&&i.url)||'';
     if(sameApi(u)){ var a=window.__SMIOS_APP_AUTH__||A; o=o||{};
        var h=new Headers(o.headers||{});
        h.set('X-Smios-Device-Id', a.device_id);
        h.set('X-Smios-App-Ts', ''+a.ts);
        h.set('X-Smios-App-Sign', a.sign);
        h.set('X-Device-Id', a.idfv||a.device_id);
        o.headers=h; }
     return of.call(this,i,o); };
  var op=XMLHttpRequest.prototype.open, os=XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open=function(m,u){ this.__u=u; return op.apply(this,arguments); };
  XMLHttpRequest.prototype.send=function(b){
     try{ if(sameApi(this.__u)){ var a=window.__SMIOS_APP_AUTH__||A;
           this.setRequestHeader('X-Smios-Device-Id', a.device_id);
           this.setRequestHeader('X-Smios-App-Ts', ''+a.ts);
           this.setRequestHeader('X-Smios-App-Sign', a.sign);
           this.setRequestHeader('X-Device-Id', a.idfv||a.device_id); } }catch(e){}
     return os.call(this,b); };
  // SPA 路由变化后重新同步一次，保证跳转/新开页面不丢标识
  function rePush(){
     try{
        if(window.__SMIOS_SET_APP_AUTH__){
           window.__SMIOS_SET_APP_AUTH__({device_id:'__DEVICE_ID__', idfv:'__DEVICE_ID__',
             udid:'__DEVICE_ID__', ts:__TS__, sign:'__SIGN__'});
        }
     }catch(e){}
  }
  window.addEventListener('popstate', rePush);
  window.addEventListener('hashchange', rePush);
  var ps=history.pushState, rs=history.replaceState;
  history.pushState=function(){ var r=ps.apply(this,arguments); rePush(); return r; };
  history.replaceState=function(){ var r=rs.apply(this,arguments); rePush(); return r; };
})();