import * as T from './objects-studio-three.js';
import {models} from './objects-orbit-models.js';

const stage=document.querySelector('.stage'),phone=stage.querySelector('.phone'),buttons=[...stage.querySelectorAll('.object')],reduced=matchMedia('(prefers-reduced-motion: reduce)');
const toggle=new Set([1,2,5,7,8,9,10,12]), W=2*Math.PI, clamp=(v,a,b)=>Math.max(a,Math.min(b,v)), mix=(a,b,t)=>a+(b-a)*t, ease=t=>t*t*(3-2*t);
const art=buttons.map((button,i)=>{
 const holder=document.createElement('i');holder.className='miniature';holder.setAttribute('aria-hidden','true');holder.append(button.querySelector('svg'));button.prepend(holder);
 if(i===2){const leaf=document.createElement('i');leaf.className='passport-leaf';holder.append(leaf)}
 return holder;
});
let didFallback=false;
function fallback(){
 if(didFallback)return;didFallback=true;stage.dataset.renderer='still';
 stage.addEventListener('object-action',({detail:{index:i}})=>{
  if(toggle.has(i)||reduced.matches||!art[i].animate)return;
  art[i].getAnimations().forEach(a=>a.cancel());
  if(i===0){
   const r=buttons[i].getBoundingClientRect(), s=stage.getBoundingClientRect(), p=phone.getBoundingClientRect();
   const path=flightPoints({x:r.left+r.width/2-s.left,y:r.top+r.height/2-s.top},p.left-s.left,p.top-s.top,p.width,p.height,s.width,s.height);
   art[i].animate(path.map(({x,y,bank})=>({transform:`translate(${x-path[0].x}px,${y-path[0].y}px) rotate(${bank*57.3}deg)`})),{duration:3100,easing:'linear'});
  }else art[i].animate([{transform:'none'},{transform:'translateY(-6px) rotate(-14deg) scale(1.10)'},{transform:'none'}],{duration:640,easing:'ease-in-out'});
 });
}
function flightPoints(home,pleft,ptop,pw,ph,width,height){
 const cx=pleft+pw/2,cy=ptop+ph/2,margin=height<650?28:42;
 const rx=clamp(pw/2+margin*1.10,margin,Math.max(margin,width/2-margin));
 const ry=clamp(ph/2+margin*.76,margin,Math.max(margin,height/2-margin*.72));
 // Join the loop on the same side as the button, even after the object has been dragged.
 const phase=Math.atan2((home.y-cy)/ry,(home.x-cx)/rx);
 return Array.from({length:61},(_,j)=>{
  const t=j/60,prog=clamp((t-.14)/.72,0,1),a=phase+prog*W;
  const approach=t<.14?ease(t/.14):t>.86?ease((1-t)/.14):1;
  return{x:mix(home.x,cx+rx*Math.cos(a),approach),y:mix(home.y,cy+ry*Math.sin(a),approach),bank:approach*Math.sin(a+1)*.40,head:prog};
 });
}
function init(){
 const canvas=document.createElement('canvas'),opts={alpha:true,antialias:true,powerPreference:'low-power'};
 const gl=canvas.getContext('webgl2',opts)||canvas.getContext('webgl',opts);if(!gl){fallback();return}
 const renderer=new T.WebGLRenderer({...opts,canvas,context:gl});renderer.setClearColor(0,0);renderer.setPixelRatio(Math.min(devicePixelRatio||1,1.5));renderer.toneMapping=T.ACESFilmicToneMapping;renderer.toneMappingExposure=1.16;
 const scene=new T.Scene(),camera=new T.OrthographicCamera(0,100,0,-100,.1,650);camera.position.z=320;
 scene.add(new T.HemisphereLight(0xffefd7,0xa3bbbb,2.05));const key=new T.DirectionalLight(0xfff0cf,2.7);key.position.set(-2,5,6);scene.add(key);const fill=new T.DirectionalLight(0x9cd1df,1.65);fill.position.set(4,3,-6);scene.add(fill);
 // At this scale standard materials and three lights read clearly without a costly environment map or shadow pass.
 const units=models.map((make,i)=>{
  const model=make(),carrier=new T.Group(), pivot=new T.Group(),fit=new T.Group();scene.add(carrier);carrier.add(pivot);pivot.add(fit);fit.add(model.g);
  const bounds=new T.Box3().setFromObject(model.g),size=bounds.getSize(new T.Vector3()),center=bounds.getCenter(new T.Vector3()),sizeMax=Math.max(size.x,size.y,size.z);
  fit.position.copy(center).multiplyScalar(-1);
  return{...model,carrier,pivot,sizeMax,baseX:[.39,-.13,-.17,-.12,-.17][i]??-.14,baseY:[-.59,-.30,-.22,-.24,-.10][i]??-.31,pos:{x:0,y:0},width:0,on:false,from:0,to:0,value:0,time:0,until:0,path:null,over:false};
 });
 canvas.className='objects-layer';canvas.setAttribute('aria-hidden','true');stage.append(canvas);stage.dataset.renderer='webgl';
 let dirty=true,w=0,h=0,frame=0,last=0,dead=false,phoneBounds=null,inscreen=true;
 function request(){if(!dead&&!frame&&!document.hidden&&inscreen)frame=requestAnimationFrame(draw)}
 function layout(){dirty=true;request()}
 function bounds(){
  const r=stage.getBoundingClientRect(),p=phone.getBoundingClientRect();w=r.width;h=r.height;if(!w||!h)return false;
  const scale=renderer.getPixelRatio();if(canvas.width!==Math.floor(w*scale)||canvas.height!==Math.floor(h*scale))renderer.setSize(w,h,false);
  camera.right=w;camera.bottom=-h;camera.updateProjectionMatrix();
  phoneBounds=[p.left-r.left,p.top-r.top,p.width,p.height,w,h];
  buttons.forEach((b,i)=>{const u=units[i],br=b.getBoundingClientRect();u.carrier.visible=!b.hidden;u.pos.x=br.left+br.width/2-r.left;u.pos.y=br.top+br.height/2-r.top;u.width=br.width});
  return true;
 }
 function draw(now){
  frame=0;if(dead||document.hidden||!inscreen)return;
  if(!dirty&&now-last<29){request();return}
  if(dirty&&!bounds())return;
  dirty=false;last=now;let moving=false;
  units.forEach((u,i)=>{
   if(!u.carrier.visible)return;
   const motion=!reduced.matches;let t=u.value,bounce=0,roll=0,yaw=0,x=u.pos.x,y=u.pos.y;
   if(u.until){
    const k=clamp((now-u.time)/(u.until-u.time),0,1);
    if(toggle.has(i)){t=mix(u.from,u.to,1-(1-k)**3)}
    else if(i===0&&u.path){const f=k*60,n=Math.min(Math.floor(f),59),a=u.path[n],b=u.path[n+1];x=mix(a.x,b.x,f-n);y=mix(a.y,b.y,f-n);roll=mix(a.bank,b.bank,f-n);yaw=Math.sin(Math.PI*ease(k))*1.70;t=k;if(!motion){x=u.pos.x;y=u.pos.y;roll=.35;yaw=-.55}}
    else if(i===4)t=u.to===1?ease(k):1;
    else if(i===6||i===13)t=ease(k);
    else t=Math.sin(k*Math.PI);
    u.value=t;if(k===1){u.until=0;u.path=null;buttons[i].removeAttribute('aria-busy')}else moving=true;
   }
   if(motion&&!u.until){const wave=now*.00118+i*.84;bounce=Math.sin(wave)*(u.over?1:3.4);roll+=Math.sin(wave+.44)*.041;yaw+=Math.sin(wave+.9)*(u.over?.27:.10)}
   u.carrier.position.set(x,-y+bounce,0);u.pivot.rotation.set(u.baseX,u.baseY+yaw,roll+(i%2===0?.08:-.08),'YXZ');
   const size=u.width*(i===0?1.06:i===2?.82-.19*t:.82);
   u.carrier.scale.setScalar(size/u.sizeMax);
   u.pose?.(t);
  });
  renderer.render(scene,camera);
  if((moving||!reduced.matches)&&!dead)request();
 }
 stage.addEventListener('object-action',({detail:{index:i,active}})=>{
  if(dead)return;if(dirty)bounds();
  const u=units[i],now=performance.now();
  if(toggle.has(i)){u.from=u.value;u.to=+active;u.time=now;u.until=now+(reduced.matches?1:570)}
  else if(i===0){u.path=flightPoints(u.pos,...phoneBounds);u.time=now;u.until=now+(reduced.matches?550:3180);buttons[i].setAttribute('aria-busy','true')}
  else {u.time=now;u.until=now+(reduced.matches?1:i===4?1400:i===6||i===13?1020:640);u.to=1;u.value=0;if(reduced.matches&&!toggle.has(i)&&i!==4){u.until=0;u.value=i===3?.45:0}}
  if(reduced.matches)dirty=true;
  request();
 });
 stage.addEventListener('objects-layout',layout);addEventListener('resize',layout,{passive:true});document.addEventListener('visibilitychange',request);reduced.addEventListener('change',layout);
 buttons.forEach((b,i)=>{b.addEventListener('pointerenter',e=>{units[i].over=e.pointerType==='mouse';request()});b.addEventListener('pointerleave',()=>{units[i].over=false;request()})});
 new ResizeObserver(layout).observe(stage);
 new IntersectionObserver(([entry])=>{inscreen=entry.isIntersecting;request()}).observe(stage);
 canvas.addEventListener('webglcontextlost',e=>{e.preventDefault();dead=true;cancelAnimationFrame(frame);canvas.remove();fallback()});
 request();
}
try{init()}catch{fallback()}
