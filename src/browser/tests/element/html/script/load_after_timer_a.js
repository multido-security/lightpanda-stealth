// See load_after_timer.html.
loadOrder.push('a');
setTimeout(() => {
  loadOrder.push('timer');
  const s = document.createElement('script');
  s.src = 'load_after_timer_b.js';
  document.head.appendChild(s);
}, 0);
