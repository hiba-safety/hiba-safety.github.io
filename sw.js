/* 하이바: 인터넷이 없을 때 새로고침해도 화면이 열리게 한다.
   늘 인터넷에서 먼저 받고, 받지 못할 때만 마지막에 받아 둔 화면 파일을 쓴다. 기록과 사진(서버 주소)은 건드리지 않는다.
   그만 쓰려면 이 파일을 지우지 말고 내용을 self.addEventListener('install',()=>self.skipWaiting());
   self.addEventListener('activate',()=>self.registration.unregister()); 로 바꿔 올린다 */
const C='hiba-1',KEEP=/\/$|\.(html|json|webp|svg|png|ico)$/;
self.addEventListener('install',e=>{self.skipWaiting();e.waitUntil(caches.open(C).then(c=>Promise.all(['./','lang.json'].map(u=>c.add(u).catch(()=>{})))))});
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(L=>Promise.all(L.filter(k=>k!==C).map(k=>caches.delete(k)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',e=>{
  const q=e.request,u=new URL(q.url);
  if(q.method!=='GET'||u.origin!==location.origin||!KEEP.test(u.pathname))return;
  const key=u.origin+u.pathname;
  e.respondWith(fetch(q).then(r=>{if(r.status===200&&!r.redirected){const x=r.clone();e.waitUntil(caches.open(C).then(c=>c.put(key,x)).catch(()=>{}))}return r},
    async x=>{const r=await caches.match(key);if(r)return r;throw x}));
});
