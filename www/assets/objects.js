'use strict';
const concepts = [
  ['Airplane','M12 45 42 34 46 8 53 7 57 31 81 22 90 27 59 44 59 69 69 78 67 84 51 76 36 86 31 81 43 66 41 49 15 53Z'],
  ['Suitcase','M33 22V12H65V22 M25 24H75Q81 24 81 31V78Q81 84 75 84H25Q19 84 19 78V31Q19 24 25 24Z M34 36V72 M65 36V72 M29 84V90 M71 84V90'],
  ['Passport','M26 13H74V87H26Z M26 21H74 M35 70H65 M35 77H58 M35 45A15 15 0 1 0 65 45A15 15 0 1 0 35 45 M50 30V60 M35 45H65'],
  ['Camera','M18 31H33L39 22H62L68 31H82V78H18Z M32 54A18 18 0 1 0 68 54A18 18 0 1 0 32 54 M39 54A11 11 0 1 0 61 54A11 11 0 1 0 39 54 M72 39H76'],
  ['Compass','M16 51A34 34 0 1 0 84 51A34 34 0 1 0 16 51 M40 61 47 42 66 30 57 56Z M50 10V19 M50 83V91 M10 51H18 M83 51H91'],
  ['Folded map','M12 24 36 15 64 25 88 14V77L64 87 36 77 12 87Z M36 15V77 M64 25V87 M23 52 44 39 57 60 77 44'],
  ['Globe','M17 45A32 32 0 1 0 81 45A32 32 0 1 0 17 45 M17 45H81 M49 13Q26 45 49 77Q72 45 49 13 M22 29H76 M22 61H76 M49 77V89 M32 90H67'],
  ['Boarding pass','M10 28H90V41Q77 49 90 57V73H10Z M65 29V72 M22 40H51 M22 49H44 M22 60H52 M74 37V64 M80 37V64'],
  ['Sunglasses','M10 39 17 34H39L45 41H55L62 34H84L90 39 M15 39 20 60Q30 70 40 59L44 42 M56 42 60 59Q70 70 80 60L86 39 M44 44Q50 39 56 44'],
  ['Backpack','M35 26V17Q50 8 65 17V26 M24 38Q24 22 50 22Q76 22 76 38V84H24Z M34 53H66V75H34Z M33 40H67 M18 43V72 M82 43V72'],
  ['Postcard','M12 23H88V79H12Z M56 30V72 M21 60 32 44 40 53 48 38 52 60Z M67 32H80V45H67Z M64 55H81 M64 63H78'],
  ['Binoculars','M20 32H40L46 70H11Z M60 32H80L89 70H54Z M25 32V20H37V32 M63 32V20H75V32 M43 45H57 M11 70Q28 87 46 70 M54 70Q72 87 89 70'],
  ['Tent','M8 80 49 17 92 80Z M49 17 69 80 M31 80 49 44 59 80 M5 86H95 M49 17V8'],
  ['Eiffel Tower','M49 9 44 34 36 57 19 88H36Q49 59 63 88H81L64 57 56 34 52 9Z M37 55H64 M30 69H71 M42 35H58 M44 46 59 56 M56 46 41 56'],
  ['Ice cream','M30 52H71L51 92Z M28 51Q15 38 32 30Q24 16 46 18Q39 7 54 7Q69 11 63 24Q84 26 72 40Q86 51 66 54Z M38 64 58 76 M43 77 63 64']
];
const enamel = [['#ffd5aa','#f85e43','#9b243f'],['#b4fff2','#2ec7b3','#187f93'],['#f4b0f1','#ab43af','#532977'],['#cde6ff','#8572eb','#364083'],['#acfff2','#327be8','#183585'],['#fff8ca','#f0c654','#a36f26'],['#9df6b0','#3478eb','#195080'],['#ffe2ec','#ec75a5','#a13e7c'],['#ffe295','#f2c537','#85632d'],['#ffd58c','#f68557','#a74639'],['#d3f8fd','#75c2ed','#375e96'],['#c5fbfa','#3888cd','#173a75'],['#d6fbb9','#32b994','#207271'],['#fff1b5','#e2a743','#8f5a2f'],['#ffe5ee','#f98cba','#a96569']];
const actions = ['bank near the phone','open or close the suitcase','open or close','focus and release the shutter','spin to north','unfold the map','spin the globe on its stand','separate the ticket stub','fold the arms','lift the flap','turn the card over','extend or retract the focus barrels','open the entrance','switch the tower lights','bounce the scoop'];
// Keep historical object IDs stable even though three overlapping concepts are gone.
const kept = [0,1,2,3,4,5,6,7,10,11,13,14];
const slots = {
 0:[31,17,18],1:[75,17,81],2:[26,29,21],3:[79,29,80],4:[29,53,18],5:[75,41,84],
 6:[25,41,17],7:[78,53,82],10:[26,66,20],11:[76,66,84],13:[78,80,81],14:[29,80,22]
};
const toggles = new Set([1,2,5,7,10,11,13]);
const compact=matchMedia('(max-width:650px)');
const stage = document.querySelector('.stage');
const objects = [];
function place(b,x,y,manual=true){
  const rect=stage.getBoundingClientRect(),margin=b.offsetWidth/2+3;
  const padX=margin/(rect.width||1)*100,padY=margin/(rect.height||1)*100;
  const bound=(v,p)=>Math.max(Math.min(p,50),Math.min(Math.max(100-p,50),v));
  b.style.left=`${bound(x,padX)}%`;b.style.top=`${bound(y,padY)}%`;
  if(manual)b.dataset.placed='true';
}
kept.forEach((index,slot) => {
  const [name,path]=concepts[index];
  const button = document.createElement('button');
  button.className = 'object';
  button.type = 'button';
  button.dataset.index = index;
  if ([0,1,2,6,13].includes(index)) button.classList.add("object-feature");
  button.setAttribute('aria-label', name + ': ' + actions[index] + '. Use arrow keys to move.');
  if (toggles.has(index)) button.setAttribute('aria-pressed', 'false');
  const [light, color, shade] = enamel[index];
  button.innerHTML = `<svg viewBox="0 0 100 100" aria-hidden="true"><defs><linearGradient id="metal${index}" x1="11%" y1="5%" x2="82%" y2="100%"><stop stop-color="${light}"/><stop offset=".40" stop-color="${color}"/><stop offset="1" stop-color="${shade}"/></linearGradient></defs><path d="${path}" fill="url(#metal${index})" stroke="${light}" stroke-width="2.2" stroke-linejoin="round" stroke-linecap="round"/></svg><span>${slot + 1}. ${name}</span>`;
  button.querySelector('svg').style.animationDelay = `${-index * .47}s`;
  stage.append(button);
  objects.push(button);
  const label = document.createElement('label');
  const checkbox = document.createElement('input');
  checkbox.type = 'checkbox';
  checkbox.checked = true;
  checkbox.addEventListener('change', () => { button.hidden = !checkbox.checked; stage.dispatchEvent(new Event('objects-layout')); });
  label.append(checkbox, `${slot + 1}. ${name}`);
  document.querySelector('.choices').append(label);
  let drag = null, moved = false;
  button.addEventListener('pointerdown', event => {
    if (!event.isPrimary || event.button !== 0) return;
    const rect = button.getBoundingClientRect();
    moved = false;
    drag = { x: event.clientX - rect.left - rect.width / 2, y: event.clientY - rect.top - rect.height / 2, startX: event.clientX, startY: event.clientY };
    button.setPointerCapture(event.pointerId);
  });
  button.addEventListener('pointermove', event => {
    if (!drag) return;
    if (!moved && Math.hypot(event.clientX-drag.startX,event.clientY-drag.startY) < 6) return;
    moved = true;
    const rect = stage.getBoundingClientRect();
    place(button,(event.clientX-rect.left-drag.x)/rect.width*100,(event.clientY-rect.top-drag.y)/rect.height*100);
    stage.dispatchEvent(new Event('objects-layout'));
  });
  button.addEventListener('pointerup', () => { drag = null; });
  button.addEventListener('pointercancel', () => { drag = null; moved = false; });
  button.addEventListener('click', event => {
    if (moved && event.detail !== 0) { moved = false; return; }
    if (toggles.has(index)) button.setAttribute('aria-pressed',String(button.getAttribute('aria-pressed')!=='true'));
    const status = document.querySelector('#status');
    status.textContent = name + ': ' + (toggles.has(index) && button.getAttribute('aria-pressed')==='false' ? 'reset' : actions[index]) + '.';
    stage.dispatchEvent(new CustomEvent('object-action',{detail:{index,active:button.getAttribute('aria-pressed')==='true'}}));
  });
  button.addEventListener('keydown', event => {
    const moves = { ArrowLeft: [-2, 0], ArrowRight: [2, 0], ArrowUp: [0, -2], ArrowDown: [0, 2] };
    if (!moves[event.key]) return;
    event.preventDefault();
    const [horizontal, vertical] = moves[event.key];
    place(button,parseFloat(button.style.left)+horizontal,parseFloat(button.style.top)+vertical);
    stage.dispatchEvent(new Event('objects-layout'));
  });
});
function positionObjects(reset=false){
  objects.forEach(button=>{
    if (reset) delete button.dataset.placed;
    if (button.dataset.placed) return;
    const [desktop,y,mobile]=slots[button.dataset.index];
    place(button,compact.matches?mobile:desktop,compact.matches?y-1:y,false);
  });
  stage.dispatchEvent(new Event('objects-layout'));
}
document.querySelector('#reset').addEventListener('click',()=>positionObjects(true));
compact.addEventListener('change',()=>positionObjects());
document.querySelector('#copy').addEventListener('click', async () => {
  const selected = objects.filter(b => !b.hidden).map(b=>concepts[b.dataset.index][0]).join(', ');
  try { await navigator.clipboard.writeText(selected); document.querySelector('#status').textContent = 'Selection copied.'; }
  catch { document.querySelector('#status').textContent = selected; }
});
positionObjects();
