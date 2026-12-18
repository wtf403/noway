import * as T from './objects-studio-three.js';
import {models} from './objects-orbit-models.js';
import {flightPoints} from './objects-orbit-flight.js';

const stage=document.querySelector('.stage'),phone=stage.querySelector('.phone'),buttons=[...stage.querySelectorAll('.object')],reduced=matchMedia('(prefers-reduced-motion: reduce)');
const byId=new Map(buttons.map((b,n)=>[Number(b.dataset.index),n]));
const clamp=(v,a,b)=>Math.max(a,Math.min(b,v)), mix=(a,b,t)=>a+(b-a)*t, ease=t=>t*t*(3-2*t);
const art=buttons.map((button,i)=>{
 const holder=document.createElement('i');holder.className='miniature';holder.setAttribute('aria-hidden','true');holder.append(button.querySelector('svg'));button.prepend(holder);
 holder.style.setProperty('--pocket-x',`${i%4*100/3}%`);holder.style.setProperty('--pocket-y',`${Math.floor(i/4)*20}%`);holder.style.setProperty('--pocket-open-y',`${(Math.floor(i/4)+3)*20}%`);
 if(+button.dataset.index===2){const leaf=document.createElement('i');leaf.className='passport-leaf';holder.append(leaf)}
 return holder;
});
const graph=(planeBtn)=>{
 const rect=stage.getBoundingClientRect(),p=phone.getBoundingClientRect(),point=b=>{
  const r=b.getBoundingClientRect();return {x:r.left+r.width/2-rect.left,y:r.top+r.height/2-rect.top,r:r.width/2};
 };
 return flightPoints(point(planeBtn),{x:p.left-rect.left,y:p.top-rect.top,w:p.width,h:p.height},rect.width,rect.height,buttons.filter(b=>b!==planeBtn&&!b.hidden).map(point));
};
let didFallback=false;
function fallback(){
 if(didFallback)return;didFallback=true;stage.dataset.renderer='still';
 const renderedStills=new Image();renderedStills.onload=()=>stage.classList.add('has-pocket-stills');
 renderedStills.src=new URL('./objects-pocket-stills.webp',import.meta.url).href;
 stage.addEventListener('object-action',({detail:{index:id}})=>{
  const i=byId.get(id);if(i==null||buttons[i].hasAttribute('aria-pressed')||!art[i].animate)return;
  art[i].getAnimations().forEach(a=>a.cancel());
  if(id===0){
   if(reduced.matches){art[i].animate([{transform:'rotate(-16deg)'},{transform:'none'}],{duration:350});return}
   const path=graph(buttons[i]);
   art[i].animate(path.map(({x,y,bank})=>({transform:`translate(${x-path[0].x}px,${y-path[0].y}px) rotate(${bank*57.3}deg)`})),{duration:2080,easing:'linear'});
  }else if(!reduced.matches)art[i].animate([{transform:'none'},{transform:'translateY(-4px) rotate(-14deg) scale(1.10)'},{transform:'none'}],{duration:640,easing:'ease-in-out'});
 });
}
function init(){
 const canvas=document.createElement('canvas'),opts={alpha:true,antialias:true,powerPreference:'low-power'};
 const gl=canvas.getContext('webgl2',opts)||canvas.getContext('webgl',opts);if(!gl){fallback();return}
 const renderer=new T.WebGLRenderer({...opts,canvas,context:gl});renderer.setClearColor(0,0);renderer.setPixelRatio(Math.min(devicePixelRatio||1,1.5));renderer.toneMapping=T.ACESFilmicToneMapping;renderer.toneMappingExposure=1.02;
 const scene=new T.Scene(),camera=new T.PerspectiveCamera(45,1,1,1600),distance=625;
 // Broad softbox strips and oppositely tinted rim reflections imitate a tabletop studio.
 const studio=document.createElement('canvas');studio.width=192;studio.height=96;
 const paint=studio.getContext('2d'),ambient=paint.createLinearGradient(0,0,0,96);
 for(const [at,color] of [[0,'#65749d'],[.35,'#344367'],[.67,'#222646'],[1,'#64556c']])ambient.addColorStop(at,color);
 paint.fillStyle=ambient;paint.fillRect(0,0,192,96);
 const panel=(x,y,w,h,c,a)=>{
  paint.save();paint.translate(x,y);paint.rotate(a);paint.filter='blur(2px)';paint.fillStyle=c;paint.fillRect(-w/2,-h/2,w,h);paint.restore();
 };
 for(const [x,y,w,h,color,angle] of [[23,28,55,20,'#fff9ef',-.38],[25,56,44,6,'#b8ebff',-.34],[77,24,15,42,'#ffebfb',.06],[137,42,37,42,'#b9d8ff',.23],[166,12,40,8,'#fff1c7',.04]])panel(x,y,w,h,color,angle);
 const lighting=new T.CanvasTexture(studio);lighting.colorSpace=T.SRGBColorSpace;lighting.mapping=T.EquirectangularReflectionMapping;
 const pmrem=new T.PMREMGenerator(renderer),reflections=pmrem.fromEquirectangular(lighting);
 scene.environment=reflections.texture;pmrem.dispose();lighting.dispose();
 scene.add(new T.HemisphereLight(0xd7e8ff,0xaa95bf,.89));
 const key=new T.DirectionalLight(0xffefd9,2.53);key.position.set(-4,7,8);scene.add(key);
 const fill=new T.DirectionalLight(0x9fe7ff,1.55);fill.position.set(6,1,-4);scene.add(fill);
 const rim=new T.DirectionalLight(0xefa8fd,1.30);rim.position.set(-7,1,-5);scene.add(rim);
 const falloff=document.createElement('canvas');falloff.width=64;falloff.height=64;
 const shade=falloff.getContext('2d'),edge=shade.createRadialGradient(32,32,0,32,32,30);
 edge.addColorStop(0,'rgba(0,0,2,.57)');edge.addColorStop(.44,'rgba(0,0,2,.32)');edge.addColorStop(1,'rgba(0,0,2,0)');
 shade.fillStyle=edge;shade.fillRect(0,0,64,64);
 const blur=new T.CanvasTexture(falloff);
 const shadowMaterial=new T.MeshBasicMaterial({map:blur,transparent:true,depthWrite:false,toneMapped:false});
 const angles=[[.47,-.61,-.14],[-.31,-.39,.13],[-.24,.33,.13],[-.32,.35,-.13],[-.25,-.37,-.04],[-.29,.34,.12],[-.23,-.33,.09],[-.31,.41,-.14],[-.30,-.40,-.01],[-.34,.37,.11],[-.31,-.36,.13],[-.38,.42,-.10],[-.38,-.37,.06],[-.28,.39,-.10],[-.26,-.27,.10]];
 const units=buttons.map((button,i)=>{
  const id=+button.dataset.index,model=models[id](),carrier=new T.Group(), pivot=new T.Group(),fit=new T.Group();scene.add(carrier);carrier.add(pivot);pivot.add(fit);fit.add(model.g);model.pose?.(0);
  const fog=new T.Mesh(new T.PlaneGeometry(1,1),shadowMaterial);fog.renderOrder=-2;scene.add(fog);
  const bounds=new T.Box3().setFromObject(model.g),size=bounds.getSize(new T.Vector3()),center=bounds.getCenter(new T.Vector3()),sizeMax=Math.max(size.x,size.y,size.z);
  fit.position.copy(center).multiplyScalar(-1);
  return{...model,id,toggle:button.hasAttribute('aria-pressed'),carrier,pivot,fog,sizeMax,angles:angles[id],pos:{x:0,y:0},width:0,on:false,from:0,to:0,value:0,time:0,until:0,path:null,over:false};
 });
 canvas.className='objects-layer';canvas.setAttribute('aria-hidden','true');stage.append(canvas);stage.dataset.renderer='webgl';
 let dirty=true,w=0,h=0,frame=0,last=0,dead=false,inscreen=true;
 function request(){if(!dead&&!frame&&!document.hidden&&inscreen)frame=requestAnimationFrame(draw)}
 function layout(){dirty=true;request()}
 function bounds(){
  const r=stage.getBoundingClientRect();w=r.width;h=r.height;if(!w||!h)return false;
  const scale=renderer.getPixelRatio();if(canvas.width!==Math.floor(w*scale)||canvas.height!==Math.floor(h*scale))renderer.setSize(w,h,false);
  camera.aspect=w/h;camera.fov=2*Math.atan(h/(2*distance))*180/Math.PI;camera.position.set(w/2,-h/2,distance);camera.updateProjectionMatrix();
  buttons.forEach((b,i)=>{const u=units[i],br=b.getBoundingClientRect();u.carrier.visible=u.fog.visible=!b.hidden;u.pos.x=br.left+br.width/2-r.left;u.pos.y=br.top+br.height/2-r.top;u.width=br.width});
  return true;
 }
 function draw(now){
  frame=0;if(dead||document.hidden||!inscreen)return;
  if(!dirty&&now-last<29){request();return}
  if(dirty&&!bounds())return;
  dirty=false;last=now;let moving=false;
  units.forEach((u,i)=>{
   if(!u.carrier.visible)return;
   const motion=!reduced.matches,id=u.id;let t=u.value,bounce=0,roll=0,yaw=0,x=u.pos.x,y=u.pos.y;
   if(u.until){
    const k=clamp((now-u.time)/(u.until-u.time),0,1);
    if(u.toggle){t=mix(u.from,u.to,1-(1-k)**3)}
    else if(id===0&&u.path){const f=k*60,n=Math.min(Math.floor(f),59),a=u.path[n],b=u.path[n+1];x=mix(a.x,b.x,f-n);y=mix(a.y,b.y,f-n);roll=mix(a.bank,b.bank,f-n);yaw=Math.sin(k*Math.PI*2)*.87;t=k;if(!motion){x=u.pos.x;y=u.pos.y;roll=.35;yaw=-.55}}
    else if(id===4)t=u.to===1?ease(k):1;
    else if(id===6)t=ease(k);
    else t=Math.sin(k*Math.PI);
    u.value=t;if(k===1){u.until=0;u.path=null;buttons[i].removeAttribute('aria-busy')}else moving=true;
   }
   if(motion&&!u.until){const wave=now*.00118+i*.84;bounce=Math.sin(wave)*(u.over?1:3.4);roll+=Math.sin(wave+.44)*.041;yaw+=Math.sin(wave+.9)*(u.over?.27:.10)}
   const [pitch,turn,tilt]=u.angles,correction=Math.atan2(x-w/2,distance)*.56;
   u.carrier.position.set(x,-y+bounce,0);u.pivot.rotation.set(pitch,turn+yaw-correction,roll+tilt,'YXZ');
   const size=u.width*(id===0?.96:id===2?.92-.23*t:id===1?.91-.19*t:id===6?.95:id===13?.98:.88);
   u.fog.position.set(x+u.width*.06,-y-u.width*.21+bounce*.12,-38);u.fog.scale.set(u.width*.92,u.width*.67,1);
   u.carrier.scale.setScalar(size/u.sizeMax);
   u.pose?.(t);
  });
  renderer.render(scene,camera);
  if((moving||!reduced.matches)&&!dead)request();
 }
 stage.addEventListener('object-action',({detail:{index:id,active}})=>{
  const i=byId.get(id);if(dead||i==null)return;if(dirty)bounds();
  const u=units[i],now=performance.now();
  if(u.toggle){u.from=u.value;u.to=+active;u.time=now;u.until=now+(reduced.matches?1:570)}
  else if(id===0){u.path=graph(buttons[i]);u.time=now;u.until=now+(reduced.matches?350:2080);buttons[i].setAttribute('aria-busy','true')}
  else {u.time=now;u.until=now+(reduced.matches?1:id===4?1400:id===6?1140:id===3?740:640);u.to=1;u.value=0;if(reduced.matches&&id!==4){u.until=0;u.value=id===3?.48:id===6?.18:0}}
  if(reduced.matches)dirty=true;
  request();
 });
 stage.addEventListener('objects-layout',layout);addEventListener('resize',layout,{passive:true});document.addEventListener('visibilitychange',request);reduced.addEventListener('change',layout);
 buttons.forEach((b,i)=>{b.addEventListener('pointerenter',e=>{units[i].over=e.pointerType==='mouse';request()});b.addEventListener('pointerleave',()=>{units[i].over=false;request()})});
 new ResizeObserver(layout).observe(stage);
 new IntersectionObserver(([entry])=>{inscreen=entry.isIntersecting;request()}).observe(stage);
 canvas.addEventListener('webglcontextlost',e=>{e.preventDefault();dead=true;cancelAnimationFrame(frame);canvas.remove();reflections.dispose();blur.dispose();fallback()});
 request();
}
try{init()}catch{fallback()}
