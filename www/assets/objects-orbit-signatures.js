import * as T from './objects-studio-three.js';

/*
 * Noway Pocket Charms: shared reference lighting, glazed molded material and
 * lacquered acrylic, designed for a 46 px silhouette first. Units are arbitrary.
 */
export const resin=(color,{rough=.205,metal=.035,coat=.93,env=1.04,iri=0,...other}={})=>new T.MeshPhysicalMaterial({
 color,roughness:rough,metalness:metal,clearcoat:coat,clearcoatRoughness:.12,envMapIntensity:env,
 iridescence:iri,iridescenceIOR:1.4,iridescenceThicknessRange:[110,235],specularIntensity:.9,...other
});
export const shell={
 flame:resin('#fb3b28'), apricot:resin('#ff9360'), ivory:resin('#fff1da',{iri:.12}), sunny:resin('#ffbf36'),
 berry:resin('#a82986',{iri:.24}), plum:resin('#521955'), deep:resin('#211a43',{rough:.28}),
 cyan:resin('#2ad3d9',{iri:.16}), glassBlue:resin('#2c6af2',{iri:.36}), cobalt:resin('#244bd3'),
 lilac:resin('#9365f6',{iri:.19}), lightBlue:resin('#b0f0fd',{iri:.19}), navy:resin('#13295d',{rough:.23}),
 mint:resin('#39d6ad',{iri:.16}), fresh:resin('#73ec96'), gold:resin('#ffd479',{metal:.34,rough:.19}),
 black:resin('#181529',{rough:.34}), rose:resin('#f45fa0',{iri:.14})
};
export function glaze(color, opacity=.45){return resin(color,{rough:.12,coat:1,iri:.44,transparent:true,opacity,depthWrite:false})}

export const group=()=>new T.Group();
export function mesh(g,geo,m,x=0,y=0,z=0){const o=new T.Mesh(geo,m);o.position.set(x,y,z);g.add(o);return o}
export function ellipsoid(g,m,x,y,z,a,b=a,c=a){const o=mesh(g,new T.SphereGeometry(1,28,18),m,x,y,z);o.scale.set(a,b,c);return o}
export function roundShape(w,h,r){const s=new T.Shape(),l=-w/2,b=-h/2;r=Math.min(r,w*.48,h*.48);s.moveTo(l+r,b);s.lineTo(-l-r,b);s.quadraticCurveTo(-l,b,-l,b+r);s.lineTo(-l,-b-r);s.quadraticCurveTo(-l,-b,-l-r,-b);s.lineTo(l+r,-b);s.quadraticCurveTo(l,-b,l,-b-r);s.lineTo(l,b+r);s.quadraticCurveTo(l,b,l+r,b);return s}
export function puff(g,m,x,y,z,w,h,dep=.30,r=.20,round=.10){
 const bevel=Math.min(round,dep*.42,w*.2,h*.2),profile=roundShape(w-bevel*2,h-bevel*2,r);
 const core=Math.max(.001,dep-2*bevel);
 return mesh(g,new T.ExtrudeGeometry(profile,{depth:core,bevelEnabled:true,bevelSize:bevel,bevelThickness:bevel,bevelSegments:7,curveSegments:9}),m,x,y,z-core/2)
}
export function tube(g,m,points,r=.044){return mesh(g,new T.TubeGeometry(new T.CatmullRomCurve3(points.map(p=>new T.Vector3(...p))),Math.max(14,points.length*7),r,10,false),m)}
export function bar(g,m,a,b,r=.053){const av=new T.Vector3(...a),bv=new T.Vector3(...b),d=bv.clone().sub(av);const o=mesh(g,new T.CapsuleGeometry(r,Math.max(.002,d.length()-r*2),5,12),m);o.position.copy(av).lerp(bv,.5);o.quaternion.setFromUnitVectors(new T.Vector3(0,1,0),d.normalize());return o}
export function ring(g,m,x,y,z,r,t=.065){return mesh(g,new T.TorusGeometry(r,t,12,48),m,x,y,z)}
export function profile(g,m,x,y,z,points,axis='z'){
 const o=mesh(g,new T.LatheGeometry(points.map(([r,yy])=>new T.Vector2(r,yy)),48),m,x,y,z);
 if(axis==='z')o.rotation.x=Math.PI/2;
 if(axis==='x')o.rotation.z=-Math.PI/2;
 return o;
}
function softDisk(g,m,x,y,z,r,d){
 return profile(g,m,x,y,z,[[0,-d/2],[r*.78,-d/2],[r*.91,-d*.45],[r*.98,-d*.26],[r,0],[r*.98,d*.23],[r*.90,d*.42],[r*.76,d*.49],[0,d/2]])
}
function postcardTexture(w,h,draw){const c=document.createElement('canvas');c.width=w;c.height=h;draw(c.getContext('2d'),w,h);const t=new T.CanvasTexture(c);t.colorSpace=T.SRGBColorSpace;t.anisotropy=2;return t}
function mark(g,tex,x,y,z,w,h,reverse=false){const o=mesh(g,new T.PlaneGeometry(w,h),new T.MeshStandardMaterial({map:tex,transparent:true,depthWrite:false,roughness:.61}),x,y,z);if(reverse)o.rotation.y=Math.PI;return o}

// Plush seaplane: hot-orange hull, soft cream floats, pearl-tipped swept wings.
const rotorAt=(p,x,y,z)=>{const rotor=group();p.add(rotor);rotor.position.set(x,y,z);
 for(let k=0;k<3;k++){const arm=group();arm.rotation.x=k*Math.PI*2/3+.2;rotor.add(arm);const blade=ellipsoid(arm,shell.navy,0,.33,.05,.052,.26,.084);blade.rotation.y=.33;ellipsoid(arm,shell.sunny,.008,.556,.066,.051,.057,.077)}
 return rotor
};
export function plane(){const g=group();
 profile(g,shell.flame,0,.04,0,[[.012,-1.31],[.103,-1.24],[.175,-1.02],[.255,-.72],[.397,-.34],[.452,.10],[.457,.48],[.430,.75],[.372,.94],[.26,1.08],[0,1.15]],'x');
 ellipsoid(g,shell.apricot,.25,-.235,0,.765,.218,.382);
 const canopy=ellipsoid(g,shell.navy,.235,.375,0,.50,.297,.34);
 ellipsoid(g,glaze('#62c7fb',.47),.240,.398,0,.504,.286,.345);
 tube(g,shell.ivory,[[-.17,.305,.254],[.07,.555,.264],[.29,.631,.102],[.30,.631,-.102],[.07,.555,-.264],[-.17,.305,-.254]],.027);
 for(const s of [-1,1]){
  const wing=ellipsoid(g,shell.apricot,.035,.31,s*.67,.41,.119,.827);wing.rotation.y=-.18*s;wing.rotation.x=-.13*s;
  const wg=ellipsoid(g,shell.flame,-.12,.258,s*1.245,.271,.092,.273);wg.rotation.y=-.30*s;
  const tail=ellipsoid(g,shell.flame,-.92,.27,s*.32,.245,.075,.46);tail.rotation.y=-.28*s;
  tube(g,shell.ivory,[[.43,-.19,s*.32],[.35,-.49,s*.45],[.25,-.62,s*.56]],.057);
  bar(g,shell.ivory,[-.37,-.21,s*.31],[-.45,-.61,s*.54],.056);
  ellipsoid(g,shell.ivory,.03,-.64,s*.56,.756,.174,.206);
  ellipsoid(g,shell.lightBlue,.39,-.658,s*.56,.393,.156,.195);
 }
 const tail=ellipsoid(g,shell.flame,-1.01,.40,0,.23,.415,.082);tail.rotation.z=.30;
 ellipsoid(g,shell.sunny,-1.09,.647,.008,.126,.13,.075);
 const collar=ring(g,shell.sunny,1.018,.045,0,.326,.061);collar.rotation.y=Math.PI/2;
 const rotor=rotorAt(g,1.167,.046,0);ellipsoid(g,shell.ivory,1.185,.046,0,.16,.158,.158);
 return{g,pose:t=>rotor.rotation.x=-.52+t*56}
}

// A lacquered pocket journal with a molded spine and separately hinged cover and leaf.
function journalPage(which){return postcardTexture(300,410,(c,w,h)=>{
 c.fillStyle='#fff0d3';c.fillRect(0,0,w,h);c.fillStyle='#efdbbb';c.fillRect(0,0,w,13);c.fillRect(0,h-10,w,10);
 c.strokeStyle='#d6b9b0';c.lineWidth=1.8;c.strokeRect(16,16,w-32,h-32);
 c.fillStyle='#985375';c.font='bold 14px sans-serif';c.fillText('NOWAY / FIELD NOTES',34,51);
 c.strokeStyle='#c39298';
 for(let j=0;j<7;j++){c.beginPath();c.moveTo(34,96+j*32);c.lineTo(w-34,96+j*32);c.stroke()}
 c.save();c.translate(w*.57,h*.55);c.rotate(which?-.18:.16);c.strokeStyle=which?'#a9486d':'#3b7cbc';c.lineWidth=6;
 c.strokeRect(-72,-39,144,78);c.textAlign='center';c.fillStyle=c.strokeStyle;c.font='bold 20px sans-serif';c.fillText(which?'BY AIR':'LAKESIDE',0,7);c.restore();
 })}
export function book(){const g=group(),w=1.43,h=1.92;
 puff(g,shell.plum,0,0,-.156,w,h,.275,.23,.100);
 puff(g,shell.ivory,.035,0,.025,w-.125,h-.13,.21,.15,.045);
 for(let i=0;i<4;i++)tube(g,resin('#e8caa9',{rough:.70,coat:.03,env:.32}),[[.623,-.77,.005+i*.025],[.648,0,.005+i*.025],[.623,.77,.005+i*.025]],.011);
 const hinge=group();g.add(hinge);hinge.position.set(-w/2+.025,0,.15);
 const lid=group();hinge.add(lid);lid.position.x=w/2-.025;
 puff(lid,shell.berry,0,0,.055,w,h,.20,.22,.079);
 tube(lid,shell.plum,[[-.54,-.77,.13],[-.62,-.65,.15],[-.63,0,.15],[-.62,.65,.15],[-.54,.77,.13]],.036);
 const emblem=group();emblem.position.z=.171;lid.add(emblem);
 ring(emblem,shell.gold,.044,.0,.014,.262,.025);
 for(const a of [.08,-.08])tube(emblem,shell.gold,[[.044,-.243,.012],[.044+a*1.44,-.13,.017],[.044+a*1.64,0,.023],[.044+a*1.44,.13,.017],[.044,.243,.012]],.013);
 tube(emblem,shell.gold,[[-.216,.01,.012],[.042,.019,.018],[.304,.01,.012]],.019);
 mark(lid,postcardTexture(360,480,(c,w,h)=>{c.textAlign='center';c.fillStyle='#ffdc9d';c.font='bold 31px Georgia';c.fillText('NOWAY',w/2,113);c.font='16px sans-serif';c.fillText('F I E L D   P A S S P O R T',w/2,377)}),0,0,.156,w-.1,h-.105);
 mark(lid,journalPage(0),0,0,-.048,w-.16,h-.16,true);
 mark(g,journalPage(1),.033,0,.136,w-.19,h-.19);
 const fly=group();g.add(fly);fly.position.copy(hinge.position);fly.position.z-=.008;
 const inner=journalPage(0);
 mark(fly,inner,w/2-.02,0,.006,w-.18,h-.19);
 mark(fly,inner,w/2-.02,0,-.006,w-.18,h-.19,true);
 return{g,pose:t=>{hinge.rotation.y=-2.92*t;fly.rotation.y=-2.61*t;g.position.x=.54*t}}
}

export function compass(){const g=group();
 softDisk(g,shell.navy,0,0,-.03,.84,.34);
 softDisk(g,shell.glassBlue,0,0,.075,.872,.235);
 ring(g,shell.lightBlue,0,0,.152,.787,.058);
 ring(g,shell.cyan,0,0,.181,.745,.049);
 softDisk(g,shell.cobalt,0,0,.124,.718,.15);
 // Sealed cyan crystal: the visible needle stays underneath a tinted optical shell.
 const face=postcardTexture(256,256,(c,w,h)=>{
  c.translate(w/2,h/2);c.strokeStyle='#88eaff';c.lineWidth=2;for(let i=0;i<44;i++){const a=i*2*Math.PI/44,r=i%11?105:94;c.beginPath();c.moveTo(Math.sin(a)*r,Math.cos(a)*r);c.lineTo(Math.sin(a)*115,Math.cos(a)*115);c.stroke()}
  c.fillStyle='#f5fdff';c.textAlign='center';c.font='bold 20px sans-serif';c.fillText('N',0,-68);c.font='15px sans-serif';c.fillText('S',0,80);c.fillText('W',-79,5);c.fillText('E',80,5);
 });
 const m=new T.MeshStandardMaterial({map:face,transparent:true,roughness:.64,depthWrite:false});mesh(g,new T.CircleGeometry(.704,44),m,0,0,.207);
 const needle=group();g.add(needle);needle.position.z=.231;
 const n=ellipsoid(needle,shell.flame,0,.22,.018,.104,.37,.063);n.rotation.z=-.12;
 ellipsoid(needle,shell.ivory,0,-.20,.012,.098,.31,.051);ellipsoid(g,shell.sunny,0,0,.296,.098,.098,.048);
 const crown=ring(g,shell.gold,0,.93,.023,.151,.062);crown.rotation.x=.19;
 const clear=ellipsoid(g,glaze('#4fafff',.26),0,0,.217,.722,.722,.105);clear.renderOrder=4;
 return{g,pose:t=>needle.rotation.z=-.56+(Math.PI*4+.56)*t};
}

export function suitcase(){const g=group();
 puff(g,shell.mint,0,-.045,-.095,1.20,1.47,.43,.27,.14);
 puff(g,shell.navy,0,-.045,.106,1.12,1.34,.12,.215,.046);
 puff(g,shell.lightBlue,0,-.045,.180,.962,1.176,.069,.162,.028);
 // Contrast-lined interior becomes visible when the overmolded front opens.
 puff(g,shell.apricot,-.18,.16,.227,.37,.40,.142,.099,.047);
 puff(g,shell.ivory,.205,-.238,.225,.37,.49,.125,.105,.042);
 bar(g,shell.cobalt,[-.421,-.32,.32],[.421,-.32,.32],.032);
 const hinge=group();g.add(hinge);hinge.position.set(-.55,-.05,.20);
 const lid=group();hinge.add(lid);lid.position.x=.55;
 puff(lid,shell.cyan,0,0,.167,1.16,1.37,.34,.24,.125);
 puff(lid,shell.mint,0,0,.004,1.05,1.25,.115,.19,.046);
 for(const x of [-.30,-.10,.10,.30])tube(lid,x===-.10?shell.lightBlue:shell.cyan,[[x,-.47,.271],[x,-.40,.331],[x,.37,.330],[x,.50,.272]],.035);
 puff(lid,shell.gold,.525,-.09,.204,.142,.18,.106,.046,.043);
 for(const x of [-.36,.36]){
  ellipsoid(g,shell.navy,x,-.77,-.102,.132,.131,.121);
  ellipsoid(g,shell.ivory,x,-.77,-.014,.078,.080,.050);
 }
 const hand=group();g.add(hand);hand.position.y=.66;
 tube(hand,shell.navy,[[-.27,-.08,.02],[-.27,.17,.02],[-.20,.287,.02],[.20,.287,.02],[.27,.17,.02],[.27,-.08,.02]],.056);
 bar(hand,shell.sunny,[-.20,.272,.04],[.20,.272,.04],.073);
 return{g,pose:t=>{hinge.rotation.y=-1.98*t;g.position.x=.15*t;hand.position.y=.66+.105*t}};
}

export function camera(){const g=group();
 puff(g,shell.lilac,0,-.007,0,1.75,1.042,.63,.29,.174);
 puff(g,shell.ivory,0,.257,.019,1.67,.290,.60,.119,.109);
 puff(g,shell.lilac,-.21,.52,.015,.52,.22,.38,.09,.078);
 softDisk(g,shell.flame,.54,.55,.023,.079,.092).rotation.x=0;
 const lens=group();g.add(lens);lens.position.set(.19,-.077,.31);
 softDisk(lens,shell.navy,0,0,.115,.438,.285);
 ring(lens,shell.glassBlue,0,0,.235,.355,.059);
 ring(lens,shell.cyan,0,0,.274,.273,.026);
 ellipsoid(lens,shell.navy,0,0,.252,.262,.262,.071);
 ellipsoid(lens,glaze('#317efb',.66),0,0,.302,.222,.222,.113).renderOrder=5;
 ellipsoid(lens,glaze('#57efff',.36),-.037,.024,.337,.165,.17,.071).renderOrder=6;
 puff(g,shell.glassBlue,-.495,.29,.306,.389,.186,.089,.068,.034);
 const flash=ellipsoid(g,shell.ivory,-.50,.30,.393,.13,.065,.05);flash.visible=false;
 const shutter=group();shutter.position.z=.401;lens.add(shutter);
 for(let i=0;i<6;i++){const a=i*Math.PI/3,f=group();f.rotation.z=a;shutter.add(f);const blade=ellipsoid(f,shell.navy,0,.132,0,.087,.077,.01);blade.rotation.z=-.38}
 return{g,pose:t=>{lens.position.z=.31+.23*Math.min(1,t*1.25);flash.visible=t>.985;
  shutter.scale.setScalar(.65+(1-t)*.42);shutter.rotation.z=-t*.71;shutter.visible=t>.53}};

}

export function globe(){const g=group(),orb=group();g.add(orb);orb.position.y=.195;
 const sphere=resin('#246cb2',{rough:.25,iri:.13}),brass=resin('#e1af65',{metal:.36,rough:.23});
 ellipsoid(orb,sphere,0,0,0,.608);
 // Reuse the candy pass's rounded land appearance and separately mounted meridian.
 for(const [a,b,w,h] of [[.19,.51,.249,.139],[.55,-.10,.177,.23],[-.74,.28,.267,.19],[2.20,.34,.231,.15],[-2.40,-.22,.213,.132]]){
  const tile=ellipsoid(orb,shell.mint,Math.sin(a)*Math.cos(b)*.550,Math.sin(b)*.550,Math.cos(a)*Math.cos(b)*.550,w,h,.123);
  tile.rotation.y=a;tile.rotation.x=-b;
 }
 const meridian=group();meridian.position.y=.195;meridian.rotation.set(.17,.48,-.21);g.add(meridian);
 const track=[];for(let i=0;i<=30;i++){const a=(.44+i*4.35/30);track.push([-.681*Math.sin(a),.681*Math.cos(a),0]);}
 tube(meridian,brass,track,.041);
 for(const end of [track.at(0),track.at(-1)])ellipsoid(meridian,brass,...end,.061);
 bar(g,brass,[0,-.625,0],[0,-.443,0],.072);
 softDisk(g,shell.navy,0,-.675,0,.348,.139).rotation.x=0;
 softDisk(g,shell.lightBlue,0,-.638,0,.285,.095).rotation.x=0;
 return{g,pose:t=>orb.rotation.y=-.14+t*Math.PI*2};
}

