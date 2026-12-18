import * as T from './objects-studio-three.js';
const TAU=Math.PI*2, D=Math.PI/180;
const group=()=>new T.Group();
const mat=(color,metalness=.08,roughness=.45,more={})=>new T.MeshStandardMaterial({color,metalness,roughness,...more});
const cream=mat('#eadfc2',.38,.27), red=mat('#ba513b',.36,.32), ink=mat('#173c42',.34,.36), steel=mat('#b3b7b1',.78,.27), dark=mat('#232c2e',.6,.34), gold=mat('#c99754',.78,.28);
function mesh(g,geo,m,x=0,y=0,z=0){const o=new T.Mesh(geo,m);o.position.set(x,y,z);g.add(o);return o}
function ball(g,m,x,y,z,a,b,c){const o=mesh(g,new T.SphereGeometry(1,32,20),m,x,y,z);o.scale.set(a,b,c);return o}
function rod(g,m,a,b,r=.025){const av=new T.Vector3(...a),bv=new T.Vector3(...b),n=bv.clone().sub(av);const o=mesh(g,new T.CylinderGeometry(r,r,n.length(),12),m);o.position.copy(av).lerp(bv,.5);o.quaternion.setFromUnitVectors(new T.Vector3(0,1,0),n.normalize());return o}
function tube(g,pts,m,r=.014,closed=false){const curve=new T.CatmullRomCurve3(pts.map(p=>new T.Vector3(...p)),closed);return mesh(g,new T.TubeGeometry(curve,Math.max(24,pts.length*4),r,8,closed),m)}
function latheX(g,pts,m,y=0,z=0){const geo=new T.LatheGeometry(pts.map(([x,r])=>new T.Vector2(r,x)),64);const o=mesh(g,geo,m,0,y,z);o.rotation.z=-Math.PI/2;return o}
function texture(w,h,draw){const c=document.createElement('canvas');c.width=w;c.height=h;const ctx=c.getContext('2d');draw(ctx,w,h);const t=new T.CanvasTexture(c);t.colorSpace=T.SRGBColorSpace;t.anisotropy=4;return t}
function mapped(tex,roughness=.65,metalness=.03){return mat('#ffffff',metalness,roughness,{map:tex})}
function ringSurface(g,rows,m){const n=rows[0].length, pos=[],idx=[];for(const row of rows)for(const p of row)pos.push(...p);for(let j=0;j<rows.length-1;j++)for(let k=0;k<n;k++){const a=j*n+k,b=j*n+(k+1)%n,c=(j+1)*n+(k+1)%n,d=(j+1)*n+k;idx.push(a,d,b,b,d,c)}const geo=new T.BufferGeometry();geo.setAttribute('position',new T.Float32BufferAttribute(pos,3));geo.setIndex(idx);geo.computeVertexNormals();const side=m.clone();side.side=T.DoubleSide;return mesh(g,geo,side)}
function hull(g,sections,m){const rows=sections.map(([x,cy,rz,ry])=>Array.from({length:48},(_,k)=>{const t=TAU*k/48;return[x,cy+ry*Math.cos(t),rz*Math.sin(t)]}));return ringSurface(g,rows,m)}
function wing(g,s,rootY,rootX,sections,m){const rows=sections.map(([span,chord,offset,drop,thick])=>Array.from({length:40},(_,i)=>{const t=TAU*i/40, u=(1-Math.cos(t))/2;return[rootX+offset+chord*(.45-u),rootY+drop+Math.sin(t)*thick*(1.15-.65*u)+.028*Math.sin(u*Math.PI),s*span]}));return ringSurface(g,rows,m)}
function poly(g,verts,m){const geo=new T.BufferGeometry();geo.setAttribute('position',new T.Float32BufferAttribute(verts.flat(),3));let idx=[];for(let i=1;i<verts.length-1;i++)idx.push(0,i,i+1);geo.setIndex(idx);geo.computeVertexNormals();const s=m.clone();s.side=T.DoubleSide;return mesh(g,geo,s)}
function noseRing(g,x,y,r,rad,m){const o=mesh(g,new T.TorusGeometry(r,rad,12,64),m,x,y,0);o.rotation.y=Math.PI/2;return o}
function decal(g,tex,w,h,x,y,z){let m=mapped(tex,.5,.18);m.transparent=true;m.depthWrite=false;m.polygonOffset=true;m.polygonOffsetFactor=-2;return mesh(g,new T.PlaneGeometry(w,h),m,x,y,z)}
export function airplane(){
const g=group(),body=group();g.add(body);
hull(body,[[-2.53,.24,.012,.016],[-2.38,.23,.09,.09],[-1.8,.17,.16,.16],[-1.1,.12,.265,.25],[-.55,.1,.40,.34],[.03,.09,.445,.39],[.6,.08,.43,.395],[1.15,.09,.374,.38],[1.5,.1,.315,.32],[1.52,.10,.01,.01]],cream);
const glass=mat('#204550',.55,.19);
hull(body,[[-.87,.27,.23,.05],[-.66,.37,.31,.27],[-.48,.42,.33,.32],[.27,.45,.331,.30],[.6,.37,.32,.20],[.82,.29,.265,.06]],glass);
for(const s of [-1,1]){
 const z=v=>s*v;
 tube(body,[[-.88,.29,z(.21)],[-.62,.43,z(.31)],[-.43,.48,z(.322)],[.27,.46,z(.334)],[.6,.38,z(.32)],[.83,.29,z(.26)]],cream,.025);
 for(const x of [-.54,-.13,.28])rod(body,cream,[x,.48,z(.319)],[x-.10,.69,z(.182)],.019);
 tube(body,[[-2.37,.25,z(.093)],[-1.83,.23,z(.16)],[-1.1,.20,z(.265)],[-.55,.19,z(.39)],[.03,.18,z(.434)],[.60,.18,z(.419)],[1.24,.17,z(.35)]],red,.032);
 let decalTex=texture(400,100,c=>{c.font='bold 59px Georgia';c.textAlign='center';c.fillStyle='#234244';c.fillText('NOWAY',200,66)});
 const dc=decal(body,decalTex,.71,.18,.06,.065,z(.449));if(s<0)dc.rotation.y=Math.PI;
 const sec=[[.15,1.24,0,0,.10],[.7,1.18,0,-.015,.093],[1.6,1.02,-.09,.025,.078],[2.45,.78,-.19,.10,.059],[2.60,.64,-.24,.12,.051]];
 wing(body,s,.77,-.075,sec,cream);wing(body,s,.77,-.075,[sec.at(-1),[2.76,.56,-.26,.14,.044],[2.87,.38,-.28,.155,.033],[2.92,.04,-.30,.16,.012]],red);
 for(const x of [-.62,.33])rod(body,steel,[x,-.05,z(.34)],[x*.69-.08,.78,z(1.69)],.028);
 rod(body,dark,[-.85,.12,z(.35)],[.15,.78,z(1.61)],.012);
 tube(body,[[-.45,.84,z(.92)],[-.54,.88,z(1.60)],[-.55,.93,z(2.40)]],mat('#a99e86',.35,.4),.009);
 wing(body,s,.34,-1.93,[[.04,.76,.02,0,.048],[.55,.65,-.04,.015,.04],[1.06,.35,-.15,.025,.023],[1.19,.02,-.16,.026,.012]],red);
 const f=group();f.position.set(-.08,-.80,z(.79));body.add(f);
 hull(f,[[-1.64,.06,.006,.013],[-1.48,.04,.093,.096],[-.99,.02,.18,.14],[-.30,0,.214,.18],[.40,-.005,.215,.18],[1.09,.025,.18,.16],[1.42,.10,.115,.088],[1.61,.18,.008,.012]],steel);
 tube(f,[[-1.47,.055,z(.093)],[-.99,.02,z(.182)],[-.3,0,z(.216)],[.4,-.005,z(.217)],[1.05,.025,z(.18)],[1.42,.1,z(.112)]],ink,.021);
 for (const [x,zf] of [[.68,.77],[-.75,.77]])rod(body,dark,[x*.60,-.18,z(.32)],[x,-.69,z(zf)],.034);
 rod(body,steel,[.63,-.68,z(.78)],[-.54,-.15,z(.34)],.017);
}
rod(body,steel,[-.8,-.72,-.79],[-.8,-.72,.79],.03);rod(body,steel,[.63,-.72,-.79],[.63,-.72,.79],.03);
let fin=new T.Shape();fin.moveTo(-2.46,.22);fin.bezierCurveTo(-2.35,.46,-2.32,.95,-2.28,1.10);fin.quadraticCurveTo(-2.18,1.27,-2.03,1.12);fin.bezierCurveTo(-1.74,.69,-1.51,.39,-1.22,.28);fin.closePath();
let fg=new T.ExtrudeGeometry(fin,{depth:.045,bevelEnabled:true,bevelThickness:.022,bevelSize:.022,bevelSegments:3,steps:1});mesh(body,fg,red,0,0,-.022);
for(const s of [-1,1])poly(body,[[-2.32,.81,s*.053],[-1.84,.81,s*.053],[-1.90,.92,s*.053],[-2.31,.92,s*.053]],cream);
latheX(body,[[1.28,0],[1.28,.30],[1.34,.365],[1.43,.38],[1.67,.36],[1.72,.32],[1.72,.265],[1.64,.265],[1.63,0]],red,.10);
noseRing(body,1.70,.10,.314,.028,steel);latheX(body,[[1.638,0],[1.642,.264],[1.649,0]],dark,.10);
for(let i=0;i<9;i++){let a=i*TAU/9;rod(body,dark,[1.66,.1+.08*Math.cos(a),.08*Math.sin(a)],[1.66,.1+.231*Math.cos(a),.231*Math.sin(a)],.035)}
const prop=group();prop.position.set(1.79,.10,0);body.add(prop);
for(let i=0;i<3;i++){const blade=group();blade.rotation.x=i*TAU/3-.3;prop.add(blade);const q=ball(blade,dark,.009,.47,0,.027,.41,.085);q.rotation.y=.35;ball(blade,gold,.008,.818,.004,.024,.07,.05);}
ball(body,steel,1.82,.10,0,.18,.125,.125);
return{g,prop};
}
function rectShape(w,h,r){let s=new T.Shape(),x=-w/2,y=-h/2;s.moveTo(x+r,y);s.lineTo(x+w-r,y);s.quadraticCurveTo(x+w,y,x+w,y+r);s.lineTo(x+w,y+h-r);s.quadraticCurveTo(x+w,y+h,x+w-r,y+h);s.lineTo(x+r,y+h);s.quadraticCurveTo(x,y+h,x,y+h-r);s.lineTo(x,y+r);s.quadraticCurveTo(x,y,x+r,y);return s}
function slab(g,w,h,r,depth,m,x=0,y=0,z=0){const geo=new T.ExtrudeGeometry(rectShape(w,h,r),{depth,bevelEnabled:true,bevelSegments:3,steps:1,bevelSize:.018,bevelThickness:.012,curveSegments:8});return mesh(g,geo,m,x,y,z)}
function stamped(c,x,y,t,a,color){c.save();c.translate(x,y);c.rotate(a);c.strokeStyle=color;c.fillStyle=color;c.lineWidth=3;c.strokeRect(-93,-42,186,84);c.strokeRect(-88,-37,176,74);c.textAlign='center';c.font='bold 18px sans-serif';c.fillText(t,0,-7);c.font='13px Georgia';c.fillText('NOWAY  •  FIELD NOTES',0,19);c.restore()}
function fieldPage(left){return texture(512,760,(c,w,h)=>{c.fillStyle=left?'#eee1c6':'#eee7d5';c.fillRect(0,0,w,h);
 c.strokeStyle='#99b0a04f';c.lineWidth=1.1;for(let k=-30;k<100;k++){c.beginPath();for(let x=0;x<=w;x+=4){const y=k*9+21*Math.sin(x/33+k*.12)+39*Math.sin(x/94+k*.04);x?c.lineTo(x,y):c.moveTo(x,y)}c.stroke()}
 c.fillStyle='#244a4c';c.font='bold 15px sans-serif';c.fillText('N O W A Y   /   C A R N E T',36,58);c.strokeStyle='#8b9a87';c.beginPath();c.moveTo(36,84);c.lineTo(476,84);c.stroke();c.font='italic 48px Georgia';c.fillText(left?'The route':'Field notes',36,167);c.font='15px sans-serif';c.fillText(left?'DEPARTURES & RETURNS':'PLACES WORTH KEEPING',38,205);
 if(left){c.save();c.translate(250,430);c.strokeStyle='#7b948b';c.lineWidth=2;for(let i=0;i<6;i++){c.beginPath();c.ellipse(0,0,178-i*23,122,0,0,TAU);c.stroke()}for(let i=0;i<4;i++){c.beginPath();c.ellipse(0,0,177,121-i*29,0,0,TAU);c.stroke()}c.setLineDash([5,8]);c.strokeStyle='#974735';c.lineWidth=4;c.beginPath();c.moveTo(-115,34);c.quadraticCurveTo(0,-130,144,-20);c.stroke();c.restore()}else{stamped(c,192,340,'LAKESIDE',-.16,'#9a5142');stamped(c,315,479,'BY AIR',.11,'#426f71');}
 c.font='16px Georgia';c.fillStyle='#596a5e';c.fillText('Travel slowly. Remember clearly.',36,670);c.fillText(left?'02':'03',445,710);
 })}
function face(g,tex,w,h,x,y,z,back=false){const o=mesh(g,new T.PlaneGeometry(w,h),mapped(tex,.72,.04),x,y,z);if(back)o.rotation.y=Math.PI;return o}
function seeded(seed){return()=>((seed=(seed*1664525+1013904223)>>>0)/4294967296)}
export function passport(){
 const g=group(), W=2.42,H=3.29;const leather=mat('#193d39',.13,.60),leaf=mat('#d4c6a6',.08,.8);
 slab(g,W,H,.105,.075,leather,0,0,-.15);slab(g,W-.09,H-.08,.085,.175,leaf,0,0,-.075);
 for(let i=0;i<6;i++)slab(g,W-.085-.007*(i%2),H-.082,.073,.005,mat(i%2?'#b3a48e':'#e6dbc3',.01,.8),0,0,-.068+i*.029);
 face(g,fieldPage(false),W-.14,H-.14,0,0,.121);
 const pivot=group();g.add(pivot);pivot.position.set(-W/2+.018,0,.147);const cover=group();pivot.add(cover);cover.position.x=W/2-.018;slab(cover,W,H,.105,.078,leather);
 const front=texture(640,900,(c,w,h)=>{const rnd=seeded(88);c.fillStyle='#234742';c.fillRect(0,0,w,h);for(let i=0;i<90000;i++){let x=rnd()*w,y=rnd()*h;c.fillStyle=rnd()>.46?'rgba(238,234,178,.10)':'rgba(5,18,18,.15)';c.fillRect(x,y,1+rnd()*2,1+rnd()*2)}
 const sheen=c.createLinearGradient(0,0,w,h);sheen.addColorStop(0,'#849a7650');sheen.addColorStop(.6,'#091b1810');sheen.addColorStop(1,'#07171640');c.fillStyle=sheen;c.fillRect(0,0,w,h);
 c.strokeStyle='#c6ad78';c.lineWidth=2;c.strokeRect(35,37,w-70,h-74);c.strokeStyle='#b79b6a';c.lineWidth=.8;c.strokeRect(40,42,w-80,h-84);c.textAlign='center';c.fillStyle='#f1dca8';c.font='22px Georgia';c.fillText('N  O  W  A  Y',w/2,125);c.font='italic 72px Georgia';c.fillText('Field',w/2,249);c.font='66px Georgia';c.fillText('Passport',w/2,317);
 const x=w/2,y=510;const foil=c.createLinearGradient(x-110,y-105,x+130,y+100);foil.addColorStop(0,'#f5dba4');foil.addColorStop(.42,'#c6a165');foil.addColorStop(.7,'#fbe5ad');foil.addColorStop(1,'#bca06e');c.strokeStyle=foil;c.lineWidth=3;for(let k=0;k<4;k++){c.beginPath();c.ellipse(x,y,103-k*28,102,0,0,TAU);c.stroke()}for(let k=0;k<3;k++){c.beginPath();c.ellipse(x,y,103,82-k*30,0,0,TAU);c.stroke()}c.beginPath();c.moveTo(x-138,y+55);c.bezierCurveTo(x-120,y+148,x+212,y-113,x+127,y-60);c.stroke();c.font='15px sans-serif';c.fillText('A T L A S   O F   M E M O R I E S',w/2,754);c.font='italic 18px Georgia';c.fillText('Carnet de voyage',w/2,797);});
 face(cover,front,W-.06,H-.06,0,0,.092);face(cover,fieldPage(true),W-.075,H-.07,0,0,-.014,true);
 for(let s=-1;s<=1;s++){rod(cover,mat(s===0?'#33594b':'#18332e',.1,.63),[-W/2+.07+s*.024,-H/2+.08,.089],[-W/2+.07+s*.024,H/2-.08,.089],.011)}
 const fly=group();g.add(fly);fly.position.copy(pivot.position);fly.position.z-=.026;
 const sheet=mesh(fly,new T.PlaneGeometry(W-.11,H-.11,8,8),mapped(fieldPage(true)),W/2-.03,0,0);const verso=mesh(fly,new T.PlaneGeometry(W-.11,H-.11,8,8),mapped(fieldPage(true)),W/2-.03,0,-.0015);verso.rotation.y=Math.PI;
 return {g,pivot,fly,W};
}
function disk(g,r,h,m,z=0){const o=mesh(g,new T.CylinderGeometry(r,r,h,96),m,0,0,z);o.rotation.x=Math.PI/2;return o}
function tor(g,R,r,m,z=0){return mesh(g,new T.TorusGeometry(R,r,16,96),m,0,0,z)}
export function compass(){
 const g=group(),dial=group();g.add(dial);const brass=mat('#b99154',.82,.27),rim=mat('#e1ba78',.76,.23);
 disk(dial,1.37,.30,brass);tor(dial,1.28,.087,rim,.156);tor(dial,1.345,.029,dark,.048);tor(dial,1.343,.022,rim,-.10);disk(dial,1.19,.027,mat('#253e3e'),.142);
 const tex=texture(768,768,(c,w,h)=>{c.translate(w/2,h/2);c.fillStyle='#203e40';c.fillRect(-w/2,-h/2,w,h);c.strokeStyle='#c4b383';c.lineWidth=1;for(const r of [240,249,330,340,358]){c.beginPath();c.arc(0,0,r,0,TAU);c.stroke()}
 for(let i=0;i<120;i++){c.save();c.rotate(i*Math.PI/60);c.strokeStyle=i%5===0?'#f3dda1':'#98a58e';c.lineWidth=i%5===0?3:1;c.beginPath();c.moveTo(0,-337);c.lineTo(0,-(i%10===0?301:i%5===0?312:322));c.stroke();c.restore()}
 for(let i=0;i<8;i++){c.save();c.rotate(i*TAU/8);c.fillStyle=i%2?'#68857b':'#c1b188';c.beginPath();c.moveTo(0,i%2?-148:-211);c.lineTo(18,-25);c.lineTo(0,-4);c.closePath();c.fill();c.fillStyle='#466764';c.beginPath();c.moveTo(0,i%2?-148:-211);c.lineTo(-18,-25);c.lineTo(0,-4);c.closePath();c.fill();c.restore()}
 c.textAlign='center';c.textBaseline='middle';for(const [i,l] of [...'NESW'].entries()){c.fillStyle=i?'#f2dca3':'#f0ac7b';c.font='49px Georgia';c.fillText(l,Math.sin(i*Math.PI/2)*268,-Math.cos(i*Math.PI/2)*268)}c.font='14px sans-serif';c.fillStyle='#e6d5ac';c.fillText('N O W A Y',0,134);c.font='italic 14px Georgia';c.fillText('Survey & Navigation',0,154);});
 const md=mapped(tex,.51,.19);mesh(dial,new T.CircleGeometry(1.196,96),md,0,0,.165);
 const needle=group();dial.add(needle);needle.position.z=.20;
 for(const [s,m1,m2] of [[1,red,mat('#d27c5d',.4,.3)],[-1,steel,cream]]){poly(needle,[[0,s*.95,0],[.115,0,.02],[0,0,.09]],m1);poly(needle,[[0,s*.95,0],[0,0,.09],[-.115,0,.02]],m2);}
 ball(dial,rim,0,0,.29,.09,.09,.055);
 const bow=tor(g,.295,.049,brass,0);bow.position.y=1.53;rod(g,rim,[0,1.25,0],[0,1.45,0],.109);
 for(let i=0;i<56;i++){let a=i*TAU/56;rod(g,brass,[1.36*Math.cos(a),1.36*Math.sin(a),-.085],[1.36*Math.cos(a),1.36*Math.sin(a),.024],.009)}
 return{g,needle};
}
