import * as T from './objects-studio-three.js';
import {resin,glaze,shell as s,group,mesh,ellipsoid,puff,profile,tube,bar,ring,plane,book,compass,suitcase,camera,globe} from './objects-orbit-signatures.js';

const join=make=>{const g=group();return{g,...make(g)}};
const paper=resin('#ffebc7',{rough:.60,coat:.12,env:.45});
function stripe(g,m,a,b,r=.026){return bar(g,m,a,b,r)}
function roundedTri(g,m,coords,depth=.135,bevel=.048){
 const path=new T.Shape();coords.forEach(([x,y],i)=>i?path.lineTo(x,y):path.moveTo(x,y));path.closePath();
 return mesh(g,new T.ExtrudeGeometry(path,{depth,bevelEnabled:true,bevelSize:bevel,bevelThickness:bevel,bevelSegments:5,curveSegments:8}),m);
}

function map(){return join(g=>{
 const parts=[];
 for(let i=0;i<3;i++){
  const leaf=group();g.add(leaf);parts.push(leaf);
  puff(leaf,i===1?s.sunny:s.ivory,0,0,0,.63,1.16,.115,.105,.05);
  for(let k=0;k<3;k++){const y=-.37+.29*k;stripe(leaf,i===1?paper:s.sunny,[-.25,y,.062],[.252,y+.12,.062],.020)}
  tube(leaf,s.mint,[[-.25,-.31+i*.07,.071],[-.13,-.08+i*.09,.084],[.068,-.20+i*.13,.083],[.25,.10+i*.085,.076]],.039);
  if(i===1)ellipsoid(leaf,s.flame,.10,.12,.094,.070,.089,.047);
 }
 return{pose:t=>{parts[0].rotation.y=-.65*(1-t);parts[2].rotation.y=.73*(1-t);for(let i=0;i<3;i++)parts[i].position.x=(i-1)*(.49+.135*t)}};
})}

function ticket(){return join(g=>{
 const stub=group();g.add(stub);
 puff(g,s.ivory,-.285,0,0,1.30,.74,.183,.12,.075);
 puff(stub,s.rose,.15,0,0,.51,.74,.183,.12,.075);
 const brand=ellipsoid(g,s.glassBlue,-.60,.20,.110,.116,.075,.029);brand.rotation.z=.13;
 stripe(g,s.glassBlue,[-.42,.215,.112],[.195,.215,.112],.035);
 stripe(g,s.berry,[-.66,.053,.12],[-.19,.053,.12],.023);
 for(let i=0;i<14;i++)stripe(g,s.deep,[-.674+i*.059,-.219,.119],[-.674+i*.059,-.096,.119],i%3?.012:.02);
 for(let i=0;i<5;i++)ellipsoid(stub,s.ivory,-.046,-.24+i*.12,.115,.016,.016,.011);
 return{pose:t=>{stub.position.x=.51+t*.35;stub.rotation.z=-t*.19;stub.rotation.y=-t*.39}};
})}

function postcard(){return join(g=>{
 puff(g,s.ivory,0,0,0,1.75,1.065,.189,.128,.076);
 puff(g,s.lightBlue,0,0,.093,1.574,.894,.113,.110,.041);
 const mout=roundedTri(g,s.mint,[[-.73,-.329],[-.28,.142],[-.06,-.108],[.23,.106],[.73,-.329]],.062,.025);mout.position.z=.116;
 ellipsoid(g,s.sunny,.376,.233,.179,.116,.119,.055);
 const back=group();back.rotation.y=Math.PI;back.position.z=-.101;g.add(back);
 puff(back,s.flame,.50,.251,.010,.258,.219,.083,.048,.030);ellipsoid(back,s.gold,.501,.25,.055,.053,.057,.021);
 for(let i=0;i<4;i++)stripe(back,s.cobalt,[.045,.048-i*.111,.022],[.635,.048-i*.111,.022],.017);
 tube(back,s.rose,[[-.685,-.254,.028],[-.553,-.183,.028],[-.443,-.251,.028],[-.327,-.197,.028]],.023);
 return{pose:t=>g.rotation.y=Math.PI*t};
})}
function binoculars(){return join(g=>{
 const fronts=[],halves=[];
 for(const i of [-1,1]){
  const p=group();p.position.x=i*.466;g.add(p);halves.push(p);
  profile(p,s.cobalt,0,0,0,[[0,-.47],[.23,-.47],[.28,-.42],[.30,-.31],[.324,-.12],[.363,.14],[.385,.31],[.371,.42],[.295,.48],[0,.48]]);
  ring(p,s.cyan,0,0,-.388,.245,.038);
  tube(p,s.glassBlue,[[-.218,-.159,-.353],[-.300,-.197,-.027],[-.355,-.254,.258]],.059);
  const barrel=group();barrel.position.z=.331;p.add(barrel);fronts.push(barrel);
  profile(barrel,s.navy,0,0,.015,[[0,-.18],[.269,-.18],[.282,-.042],[.317,.075],[.312,.121],[0,.121]]);
  ring(barrel,s.lightBlue,0,0,.119,.328,.057);
  ellipsoid(barrel,s.navy,0,0,.127,.264,.264,.083);
  ellipsoid(barrel,glaze('#279be8',.61),0,0,.163,.237,.237,.088).renderOrder=2;
 }
 stripe(g,s.deep,[-.42,.048,0],[.42,.048,0],.093);
 const wheel=group();wheel.position.set(0,.048,.118);g.add(wheel);
 ellipsoid(wheel,s.cyan,0,0,0,.139,.139,.096);ellipsoid(wheel,s.lightBlue,-.055,.066,.075,.029,.031,.03);
 return{pose:t=>{fronts.forEach(f=>f.position.z=.331+.246*t);halves.forEach((p,i)=>p.rotation.y=(i?1:-1)*.113*t);wheel.rotation.z=-2.3*t}};
})}
function eiffel(){return join(g=>{
 const frame=resin('#d49a59',{rough:.285,metal:.33,coat:.75}),arch=resin('#e9b775',{rough:.28,metal:.26}),stiles=resin('#af7745',{rough:.37,metal:.31}),ledge=resin('#8b5534',{rough:.33,metal:.24});
 const grid=[[-.885,.57],[-.58,.37],[-.30,.245],[.02,.170],[.36,.105],[.66,.068],[.82,.047]];
 const table=y=>{for(let i=1;i<grid.length;i++)if(y<=grid[i][0])return T.MathUtils.lerp(grid[i-1][1],grid[i][1],(y-grid[i-1][0])/(grid[i][0]-grid[i-1][0]));return grid.at(-1)[1]};
 for(const x of [-1,1])for(const z of [-1,1]){
  puff(g,frame,x*.571,-.906,z*.571,.161,.093,.161,.029,.028);
  tube(g,frame,grid.map(([y,w])=>[x*w,y,z*w]),.060);
 }
 for(const sgn of [-1,1])for(const acrossX of [false,true]){
  const cv=(v,y,depth)=>acrossX?[v,y,depth*sgn]:[depth*sgn,y,v];
  // Four identical curving arches: one under each face; attached to the feet.
  tube(g,arch,Array.from({length:9},(_,n)=>{const f=n/4-1;const y=-.345-Math.pow(Math.abs(f),3.0)*.52;return cv(f*.526,y,table(y))}),.042);
  for(const [y,top] of [[-.346,-.012],[-.012,.344],[.344,.65]])for(const t of [-1,1]){
   const a=table(y),b=table(top);
   bar(g,stiles,cv(t*a,y,a),cv(-t*b,top,b),.023);
  }
 }
 const lamps=[];
 for(const [y,w] of [[-.33,.602],[-.004,.453],[.405,.250],[.795,.154]]){
  puff(g,ledge,0,y,0,w,.072,w,.031,.024);
  const amber=resin('#f9bd6b',{rough:.27,coat:.78,emissive:'#ff9a20',emissiveIntensity:0});lamps.push(amber);
  for(const z of [-.49,.49])bar(g,amber,[-.36*w,y+.041,z*w],[.36*w,y+.041,z*w],.024);
  for(const x of [-.49,.49])bar(g,amber,[x*w,y+.041,-.36*w],[x*w,y+.041,.36*w],.024);
 }
 bar(g,frame,[0,.80,0],[0,1.038,0],.026);
 const beacon=resin('#ffe29b',{rough:.18,emissive:'#ffd484',emissiveIntensity:.02});lamps.push(beacon);
 const lamp=ellipsoid(g,beacon,0,.984,0,.046,.053,.046);
 return{pose:t=>{g.rotation.y=.35*t;lamp.scale.set(.046*(1+t*.51),.053*(1+t*.39),.046*(1+t*.51));lamps.forEach(m=>m.emissiveIntensity=t*1.38)}};
})}

function iceCream(){return join(g=>{
 profile(g,resin('#e39a49',{rough:.46,coat:.36}),0,-.275,0,[[.024,-.70],[.13,-.49],[.24,-.23],[.322,-.025],[.417,.17],[.483,.36],[.454,.39],[.38,.35],[.22,.20],[0,.22]],'y');
 for(let i=0;i<9;i++){const a=i*Math.PI*2/9;for(const z of [-1,1])tube(g,paper,[[.439*Math.cos(a),.057,.439*Math.sin(a)],[.306*Math.cos(a+.21*z),-.22,.306*Math.sin(a+.21*z)],[.182*Math.cos(a+.55*z),-.52,.182*Math.sin(a+.55*z)]],.019)}
 const scoop=group();g.add(scoop);scoop.position.y=.30;
 ellipsoid(scoop,s.rose,0,0,0,.49,.371,.453);
 for(let i=0;i<7;i++){const a=i*Math.PI*2/7;ellipsoid(scoop,s.rose,.34*Math.sin(a),-.17,.34*Math.cos(a),.173,.133,.16)}
 ellipsoid(scoop,s.ivory,-.075,.295,.016,.376,.329,.338);
 ellipsoid(scoop,s.flame,.034,.541,.051,.107,.107,.092);
 tube(scoop,s.plum,[[.03,.58,.063],[.038,.68,.060],[.139,.717,.071]],.019);
 return{pose:t=>{scoop.position.y=.30+.46*t;scoop.rotation.z=t*.17}};
})}

export const models={0:plane,1:suitcase,2:book,3:camera,4:compass,5:map,6:globe,7:ticket,10:postcard,11:binoculars,13:eiffel,14:iceCream};
