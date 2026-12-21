const drawer = document.querySelector('.nw-drawer');
const trigger = document.querySelector('.nw-menu-button');
if (drawer && trigger) {
  trigger.addEventListener('click', () => {
    drawer.showModal();
    trigger.setAttribute('aria-expanded', 'true');
    document.body.classList.add('nw-menu-open');
  });
  drawer.querySelector('.nw-close').addEventListener('click', () => drawer.close());
  drawer.addEventListener('click', event => {
    const bounds = drawer.getBoundingClientRect();
    if (event.clientX > bounds.right || event.clientY > bounds.bottom) drawer.close();
  });
  drawer.addEventListener('close', () => {
    trigger.setAttribute('aria-expanded', 'false');
    document.body.classList.remove('nw-menu-open');
    trigger.focus();
  });
  window.matchMedia('(min-width: 992px)').addEventListener('change', event => {
    if (event.matches && drawer.open) drawer.close();
  });
}
