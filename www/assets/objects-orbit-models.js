import * as T from './objects-studio-three.js';
import {airplane,passport,compass} from './objects-studio-models.js';

const mat=(color,metalness=0.09,roughness=.52)=>new T.MeshStandardMaterial({color,metalness,roughness});
const linen=mat('#e9d9b5'), jade=mat('#4a7a72'), dark=mat('#233f42'), charcoal=mat('#182329'), brass=mat('#cf9c58',.53,.32), red=mat('#b85742'), ocean=mat('#355c6a',.23), glass=mat('#63969b',.4,.24), cream=mat('#f2e7cd'), coral=mat('#dc8167'), sage=mat('#9db19a');
const G=()=>new T.Group();
function add(p,geo,m,x=0,y=0,z=0){const o=new T.Mesh(geo,m);o.position.set(x,y,z);p.add(o);return o}
function box(p,m,x,y,z,w,h,d=.1){return add(p,new T.BoxGeometry(w,h,d),m,x,y,z)}
function ball(p,m,x,y,z,w,h=w,d=w){const o=add(p,new T.SphereGeometry(1,24,14),m,x,y,z);o.scale.set(w,h,d);return o}
function cyl(p,m,x,y,z,r,h,r2=r){return add(p,new T.CylinderGeometry(r,r2,h,28),m,x,y,z)}
function disk(p,m,x,y,z,r,h){const o=cyl(p,m,x,y,z,r,h);o.rotation.x=Math.PI/2;return o}
function line(p,m,a,b,r=.021){const A=new T.Vector3(...a),B=new T.Vector3(...b),n=B.clone().sub(A);const o=cyl(p,m,0,0,0,r,n.length());o.position.copy(A).lerp(B,.5);o.quaternion.setFromUnitVectors(new T.Vector3(0,1,0),n.normalize());return o}
function ring(p,m,x,y,z,r,t=.035){return add(p,new T.TorusGeometry(r,t,8,32),m,x,y,z)}
function round(p,m,x,y,z,w,h,d=.1,r=.08){const s=new T.Shape(),l=-w/2,b=-h/2;s.moveTo(l+r,b);s.lineTo(l+w-r,b);s.quadraticCurveTo(l+w,b,l+w,b+r);s.lineTo(l+w,b+h-r);s.quadraticCurveTo(l+w,b+h,l+w-r,b+h);s.lineTo(l+r,b+h);s.quadraticCurveTo(l,b+h,l,b+h-r);s.lineTo(l,b+r);s.quadraticCurveTo(l,b,l+r,b);return add(p,new T.ExtrudeGeometry(s,{depth:d,bevelEnabled:true,bevelSize:.019,bevelThickness:.018,bevelSegments:2,curveSegments:4}),m,x,y,z-d/2)}
function panel(p,m,pts){const s=new T.Shape();pts.forEach(([x,y],n)=>n?s.lineTo(x,y):s.moveTo(x,y));s.closePath();return add(p,new T.ExtrudeGeometry(s,{depth:.045,bevelEnabled:false}),m)}
function tag(p,m){round(p,m,0,-.02,0,1.72,.93,.08,.05)}
function simple(fn){const g=G();return{g,...fn(g)}}
function suitcase(){return simple(g=>{
 round(g,jade,0,-.10,0,1.18,1.38,.54,.16);round(g,dark,0,-.10,.286,1.02,1.20,.012,.12);
 for(const x of [-.31,.31]){box(g,brass,x,-.09,.30,.06,1.16,.012);ball(g,charcoal,x,-.83,.08,.10,.11,.10)}
 const handle=G();handle.position.y=.61;g.add(handle);line(handle,brass,[-.23,0,0],[-.23,.26,0],.04);line(handle,brass,[.23,0,0],[.23,.26,0],.04);line(handle,cream,[-.23,.26,0],[.23,.26,0],.05);
 return{pose:(t)=>handle.position.y=.61+.17*t};
})}
function camera(){return simple(g=>{
 round(g,dark,0,-.08,0,1.65,.99,.48,.12);round(g,linen,0,.28,0,1.64,.33,.50,.07);round(g,brass,-.14,.56,0,.52,.23,.35,.05);
 const lens=G();g.add(lens);disk(lens,dark,.10,-.07,.33,.44,.21);ring(lens,brass,.10,-.07,.49,.36,.034);disk(lens,glass,.10,-.07,.49,.27,.08);ball(lens,ocean,.09,-.05,.53,.22,.22,.046);round(g,glass,.57,.31,.265,.23,.14,.025,.025);cyl(g,red,.50,.48,0,.10,.07);
 const flash=ball(g,cream,.60,.32,.37,.18,.15,.04);flash.visible=false;
 return{pose:t=>{lens.position.z=.24*t;flash.visible=t>.60}};
})}
function foldedMap(){return simple(g=>{
 const leaves=[];
 for(let i=0;i<3;i++){const p=G(),x=(i-1)*.52;p.position.x=x;g.add(p);leaves.push(p);round(p,i===1?linen:sage,0,0,0,.54,1.15,.07,.04);
  for(let j=0;j<4;j++){const y=-.38+j*.24;line(p,i===1?sage:cream,[-.22,y,.055],[.23,y+.15,.055],.014)}
  line(p,red,[-.24,.29-i*.22,.07],[.24,.06+i*.08,.07],.028);
 }
 return{pose:t=>{leaves[0].rotation.y=-.6*(1-t);leaves[2].rotation.y=.64*(1-t);for(let i=0;i<3;i++)leaves[i].position.x=(i-1)*(.46+.12*t)}};
})}
function globe(){return simple(g=>{
 const spin=G();spin.position.y=.19;g.add(spin);const globe=ball(spin,ocean,0,0,0,.59);
 // Contrasting land masses are embedded slightly into the sphere.
 for(const [a,b,w,h] of [[.19,.51,.24,.13],[.55,-.1,.18,.25],[-.74,.28,.27,.20],[2.20,.34,.24,.14],[-2.40,-.22,.21,.13]]){const tile=ball(spin,sage,Math.sin(a)*Math.cos(b)*.54,Math.sin(b)*.54,Math.cos(a)*Math.cos(b)*.54,w,h,.084);tile.rotation.y=a;tile.rotation.x=-b}
 const r=ring(g,brass,0,.19,0,.68,.028);r.rotation.set(.21,.44,-.23);cyl(g,brass,0,-.50,0,.08,.30);cyl(g,dark,0,-.68,0,.34,.095);
 return{pose:t=>spin.rotation.y=-.14+t*Math.PI*2};
})}
function ticket(){return simple(g=>{
 const stub=G();stub.position.x=.50;g.add(stub);round(g,linen,-.27,0,0,1.22,.78,.09,.07);round(stub,coral,.18,0,0,.46,.78,.09,.07);
 box(g,dark,-.38,.23,.065,.78,.06,.014);box(g,jade,-.49,.10,.063,.54,.04,.015);
 for(let i=0;i<14;i++)box(g,dark,-.70+i*.05,-.15,.063,i%4?.018:.029,.18,.014);
 for(let i=0;i<7;i++)ball(stub,linen,-.027,-.33+i*.11,.063,.021);
 return{pose:t=>{stub.position.x=.50+t*.27;stub.rotation.z=-t*.14}};
})}
function sunglasses(){return simple(g=>{
 for(const x of [-.49,.49]){round(g,brass,x,0,0,.77,.57,.094,.17);round(g,ocean,x,0,.064,.63,.45,.07,.14);line(g,glass,[x-.21,-.12,.111],[x+.17,.15,.111],.025)}
 line(g,brass,[-.15,.09,0],[.15,.09,0],.054);
 const legs=[];
 for(const s of [-1,1]){const p=G();p.position.set(.86*s,.03,0);g.add(p);line(p,dark,[0,0,0],[0,0,-.78],.045);line(p,brass,[0,0,-.40],[.11*s,-.10,-.95],.035);legs.push(p)}
 return{pose:t=>legs.forEach((p,i)=>p.rotation.y=(i?1:-1)*1.00*t)};
})}
function backpack(){return simple(g=>{
 round(g,dark,0,-.04,0,1.03,1.35,.63,.23);round(g,red,0,-.08,.33,.97,1.24,.18,.21);round(g,coral,0,-.36,.49,.76,.45,.14,.11);
 ring(g,brass,0,.68,0,.16,.033);for(const x of [-.35,.35]){line(g,brass,[x,.34,.47],[x,.04,.50],.021);line(g,dark,[x,.51,-.28],[x,-.62,-.33],.07)}
 const pocket=G();pocket.position.set(0,.28,.44);g.add(pocket);round(pocket,linen,0,.04,.03,.30,.14,.04,.04);
 return{pose:t=>{pocket.position.y=.28+.18*t;pocket.rotation.x=-.38*t}};
})}
function postcard(){return simple(g=>{
 round(g,linen,0,0,0,1.69,1.09,.10,.07);round(g,ocean,0,0,.06,1.49,.89,.035,.04);const sun=ball(g,coral,.31,.21,.085,.14,.125,.025);
 let p=panel(g,sage,[[-.70,-.36],[-.36,.13],[-.06,-.12],[.24,.07],[.69,-.36]]);p.position.z=.075;
 const back=G();back.rotation.y=Math.PI;back.position.z=-.065;g.add(back);
 round(back,cream,.48,.27,.012,.27,.20,.025,.04);round(back,red,.48,.27,.036,.18,.12,.02,.01);for(let i=0;i<4;i++)line(back,dark,[.04,.06-i*.12,.027],[.67,.06-i*.12,.027],.014);
 return{pose:t=>{g.rotation.y=t*Math.PI;sun.position.y=.21+t*.14}};
})}
function binoculars(){return simple(g=>{
 const barrels=[];
 for(const s of [-1,1]){const p=G();p.position.x=s*.40;g.add(p);barrels.push(p);
 const b=cyl(p,dark,0,0,0,.30,.97,.39);b.rotation.x=.46;
 for(const [x,y,z,r] of [[0,-.44,-.23,.35],[0,.45,.20,.25]]){const q=ring(p,brass,x,y,z,r,.035);q.rotation.x=Math.PI/2+.46;const d=cyl(p,glass,x,y,z,r,.066);d.rotation.x=.46}
 }
 line(g,brass,[-.42,.05,0],[.42,.05,0],.08);const wheel=cyl(g,dark,0,.19,.08,.14,.25);
 return{pose:t=>{barrels.forEach((b,i)=>b.rotation.z=(i?1:-1)*t*.25);wheel.rotation.y=t*Math.PI}};
})}
function tent(){return simple(g=>{
 const h=.74,w=.78,d=.55;
 for(const [s,m] of [[-1,jade],[1,sage]]){const sh=new T.BufferGeometry();sh.setAttribute('position',new T.Float32BufferAttribute([0,h,-d,0,h,d,s*w,-.58,d,s*w,-.58,-d],3));sh.setIndex([0,1,2,0,2,3]);sh.computeVertexNormals();const c=m.clone();c.side=T.DoubleSide;add(g,sh,c)}
 const f=panel(g,dark,[[-w,-.58],[0,h],[w,-.58]]);f.position.z=d-.019;const flap=G();flap.position.set(0,.62,d+.026);g.add(flap);panel(flap,coral,[[0,.08],[-.76,-1.18],[.76,-1.18]]);
 line(g,brass,[-w,-.58,d],[0,h,d],.021);line(g,brass,[w,-.58,d],[0,h,d],.021);
 return{pose:t=>flap.rotation.x=-1.1*t};
})}
function eiffel(){return simple(g=>{
 for(const x of [-1,1])for(const z of [-1,1]){line(g,brass,[x*.62,-.86,z*.48],[x*.20,-.18,z*.17],.045);line(g,brass,[x*.20,-.18,z*.17],[x*.055,.83,z*.045],.033)}
 for(const [y,w] of [[-.53,.90],[-.17,.50],[.23,.27],[.55,.17]])box(g,dark,0,y,0,w,.045,w*.74);
 for(let n=0;n<6;n++){const y=-.80+n*.25, r=Math.max(.07,.57-n*.095);for(const z of [-1,1])line(g,brass,[-r,y,z*r*.72],[r*.78,y+.25,z*r*.55],.013)}
 cyl(g,brass,0,.95,0,.014,.27);return{pose:t=>g.rotation.y=t*2*Math.PI};
})}
function iceCream(){return simple(g=>{
 const cone=cyl(g,brass,0,-.34,0,.43,1.02,0);const waffle=mat('#835c36');
 for(let i=0;i<10;i++){const a=i*Math.PI/5;for(const s of [-1,1])line(g,waffle,[.39*Math.cos(a),.10,.39*Math.sin(a)],[.14*Math.cos(a+s*.70),-.54,.14*Math.sin(a+s*.70)],.012)}
 const top=G();g.add(top);top.position.y=.28;ball(top,coral,0,0,0,.47,.41,.40);for(const x of [-.30,-.14,.05,.24,.34])ball(top,coral,x,-.22,.19,.15,.15,.145);ball(top,cream,-.095,.29,.09,.34,.33,.32);ball(top,red,.03,.54,.11,.09);
 return{pose:t=>{top.position.y=.28+.49*t;top.rotation.z=t*.12}};
})}

const fromStudioPlane=()=>{const T=airplane();return {...T,pose:t=>{T.prop.rotation.x=-.5+t*54}}};
const fromStudioBook=()=>{const B=passport();return {...B,pose:t=>{B.pivot.rotation.y=-2.9*t;B.fly.rotation.y=-2.56*t;B.g.position.x=.90*t}}};
const fromStudioCompass=()=>{const C=compass();return {...C,pose:t=>C.needle.rotation.z=-.55+(.55+2*Math.PI*2)*t}};
export const models=[fromStudioPlane,suitcase,fromStudioBook,camera,fromStudioCompass,foldedMap,globe,ticket,sunglasses,backpack,postcard,binoculars,tent,eiffel,iceCream];
