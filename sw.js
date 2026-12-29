/* 하이바: 인터넷이 없을 때 새로고침해도 화면이 열리게 한다.
   늘 인터넷에서 먼저 받고, 받지 못할 때만 마지막에 받아 둔 화면 파일을 쓴다. 기록과 사진(서버 주소)은 건드리지 않는다. 휴대폰 알림도 여기서 받아 보여 준다.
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

/* 휴대폰 알림: 서버는 종류(k)와 건수(n), 현장 수(s), 역할(r), 언어(l: 한국어, 베트남어, 중국어, 러시아어, 몽골어)만 보내고 글은 여기서 만든다. 잠금 화면에 보이므로 이름이나 현장, 서류 내용은 넣지 않는다 */
const PT={
ap:['결재할 서류가 있습니다','Có hồ sơ cần duyệt','有待审批的文件','Есть документы на согласование','Батлах бичиг баримт байна'],
hq:['본사가 확인할 서류가 있습니다','Có hồ sơ trụ sở cần kiểm tra','有待总部确认的文件','Есть документы для проверки головным офисом','Төв оффис шалгах бичиг баримт байна'],
late:['밀린 서류가 있습니다','Có hồ sơ quá hạn','有逾期未完成的文件','Есть просроченные документы','Хугацаа хэтэрсэн бичиг баримт байна'],
edu:['직무교육 기한이 다가옵니다','Sắp đến hạn đào tạo nghiệp vụ','岗位培训期限即将到期','Приближается срок обучения по должности','Албан үүргийн сургалтын хугацаа дөхөж байна'],
edux:['직무교육 기한이 지났습니다','Đã quá hạn đào tạo nghiệp vụ','岗位培训期限已过','Срок обучения по должности истёк','Албан үүргийн сургалтын хугацаа хэтэрсэн'],
on:['알림이 켜졌습니다','Đã bật thông báo','通知已开启','Уведомления включены','Мэдэгдэл асаалттай боллоо'],
test:['시험 알림입니다','Đây là thông báo thử','这是测试通知','Это пробное уведомление','Энэ бол туршилтын мэдэгдэл'],
n:['#건','# mục','# 项','# шт.','# зүйл'],
s:[' (현장 #곳)',' (# công trường)','（# 个工地）',' (объектов: #)',' (# талбай)'],
hs:['어제까지 서류를 끝내지 못한 현장 #곳','# công trường chưa hoàn thành hồ sơ tính đến hôm qua','截至昨天有 # 个工地未完成文件','Объектов с незавершёнными документами по вчерашний день: #','Өчигдрийг хүртэл бичиг баримтаа дуусгаагүй талбай: #'],
y:['어제까지 끝내지 못한 서류 #','Hồ sơ chưa xong tính đến hôm qua: #','截至昨天未完成的文件：#','Не завершено по вчерашний день: #','Өчигдрийг хүртэл дуусаагүй: #'],
go:['눌러서 하이바를 엽니다','Nhấn để mở HI-BA','点击打开 HI-BA','Нажмите, чтобы открыть HI-BA','Дарж HI-BA-г нээнэ үү'],
hi:['처리할 서류가 있으면 이렇게 알려 드립니다','Chúng tôi sẽ báo như thế này khi có hồ sơ cần xử lý','有待处理的文件时会这样通知您','Так мы сообщим о документах, требующих действий','Боловсруулах бичиг баримт байвал ингэж мэдэгдэнэ']};
self.addEventListener('push',e=>{let m={};try{m=e.data.json()||{}}catch{}
  const l=PT.ap[m.l]?m.l:0,t=(k,n)=>PT[k][l].replace('#',()=>n),k=['ap','late','edu','edux','on','test'].includes(m.k)?m.k:'',n=+m.n||0,s=+m.s||0,hq=m.r===0,many=s>1?t('s',s):'';
  const body=k==='ap'?t('n',n)+many:k==='late'?hq?t('hs',s):t('y',t('n',n))+many:k==='on'||k==='test'?t('hi'):t('go');
  e.waitUntil(self.registration.showNotification(k?t(k==='ap'&&hq?'hq':k):'하이바',{body,tag:'hiba-'+(k||'x'),renotify:true,icon:'icon-192.png',lang:['ko','vi','zh','ru','mn'][l]}))});
/* 이미 열린 하이바가 있으면 앞으로 꺼내고, 없으면 새로 연다. 근로자 QR 화면(#q-)은 건드리지 않는다 */
self.addEventListener('notificationclick',e=>{e.notification.close();e.waitUntil((async()=>{
  const L=(await self.clients.matchAll({type:'window',includeUncontrolled:true})).filter(c=>new URL(c.url).pathname===new URL('./',self.registration.scope).pathname&&!c.url.includes('#q-')),c=L.find(x=>x.focused)||L.find(x=>x.visibilityState==='visible')||L[0];
  if(c)try{await c.focus();c.postMessage({hiba:'home'});return}catch{}
  await self.clients.openWindow('./')})())});
