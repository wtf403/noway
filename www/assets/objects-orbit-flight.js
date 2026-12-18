const clamp=(v,a,b)=>Math.max(a,Math.min(b,v));
const turn=Math.PI*2;

/* Bank alongside the nearest upper shoulder, not around the whole display. A
   shape is accepted only if its swept footprint keeps clear of other charms. */
export function flightPoints(home,phone,w,h,others=[]){
 const pad=home.r*.93+4,side=home.x<phone.x+phone.w/2?1:-1;
 const range=home.r*1.30, radius=Math.min(53,Math.max(31,range));
 const overlap=(a,o)=>Math.hypot(a.x-o.x,a.y-o.y)<home.r*.82+o.r*.75;
 const phoneDepth=a=>Math.max(0,Math.min(a.x-phone.x+pad*.57,phone.x+phone.w+pad*.57-a.x,a.y-phone.y+pad*.57,phone.y+phone.h+pad*.57-a.y));
 const startedDepth=phoneDepth(home);
 for(const scale of [1,.86,.69,.54,.41,.30]){
  for(const sideDir of [side,-side]){
   for(const lift of [-1,1]){
    const pts=Array.from({length:61},(_,j)=>{
     if(!j||j===60)return {x:home.x,y:home.y,bank:0};
     const a=turn*j/60,flare=1-Math.cos(a),f=radius*scale;
     return{x:home.x+sideDir*f*.66*flare,y:home.y+lift*f*(.84*Math.sin(a)+.38*flare),bank:sideDir*(Math.sin(a)*.47+flare*.10)};
    });
    if(pts.slice(1,-1).every(a=>a.x>=pad&&a.x<=w-pad&&a.y>=pad&&a.y<=h-pad
      && phoneDepth(a)<=startedDepth+.22 && others.every(o=>!overlap(a,o)||overlap(home,o))))return pts;
   }
  }
 }
 // If the object was dragged into a corner or another charm, bank in place.
 return Array.from({length:61},(_,j)=>({x:clamp(home.x,0,w),y:clamp(home.y,0,h),bank:Math.sin(j*Math.PI/60)*.46}));
}
