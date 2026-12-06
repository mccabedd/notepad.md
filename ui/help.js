/* notepad.md Help: contents navigation, theme and Esc. Nothing here uses the app's commands (the
 * Help window may not), opens other windows or loads anything from the web. */
(function () {
  'use strict';

  const root = document.documentElement;

  /** 'light' or 'dark', from the app (src-tauri/src/help.rs); the system setting before that. */
  function setTheme(mode) {
    root.setAttribute('data-theme', mode === 'dark' ? 'dark' : 'light');
  }
  window.npHelpSetTheme = setTheme;
  if (window.__npHelpTheme === 'dark' || window.__npHelpTheme === 'light') setTheme(window.__npHelpTheme);
  else setTheme(window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');

  const main = document.getElementById('manual');
  const links = Array.from(document.querySelectorAll('nav a[href^="#"]'));

  /** Shows a section and moves the focus to its heading (so a screen reader reads from there). */
  function go(id, focus) {
    const target = document.getElementById(id);
    if (!target || !main.contains(target)) return false;
    const heading = target.matches('h2, h3') ? target : target.querySelector('h2, h3') || target;
    if (!heading.hasAttribute('tabindex')) heading.setAttribute('tabindex', '-1');
    target.scrollIntoView({ block: 'start' });
    if (focus) heading.focus({ preventScroll: true });
    mark(id);
    return true;
  }

  function mark(id) {
    for (const a of links) {
      if (a.getAttribute('href') === '#' + id) a.setAttribute('aria-current', 'true');
      else a.removeAttribute('aria-current');
    }
  }

  // Every internal link (the contents and the "see ..." links in the text) stays in this page.
  document.addEventListener('click', (e) => {
    const a = e.target.closest && e.target.closest('a[href]');
    if (!a) return;
    const href = a.getAttribute('href');
    e.preventDefault();
    if (href.startsWith('#') && go(href.slice(1), true)) history.replaceState(null, '', href);
  });

  // The contents follow the reading position.
  const sections = Array.from(main.querySelectorAll('section[id]'));
  let ticking = false;
  main.addEventListener('scroll', () => {
    if (ticking) return;
    ticking = true;
    requestAnimationFrame(() => {
      ticking = false;
      const top = main.getBoundingClientRect().top + 40;
      let current = sections[0];
      for (const s of sections) {
        if (s.getBoundingClientRect().top <= top) current = s;
        else break;
      }
      if (current) mark(current.id);
    });
  });

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !e.ctrlKey && !e.altKey && !e.metaKey && !e.shiftKey) {
      e.preventDefault();
      window.close();
    }
  });

  // No right-click menu, dragging out or dropping in.
  document.addEventListener('contextmenu', (e) => e.preventDefault());
  document.addEventListener('dragstart', (e) => e.preventDefault());
  document.addEventListener('dragover', (e) => e.preventDefault());
  document.addEventListener('drop', (e) => e.preventDefault());

  if (location.hash && !go(location.hash.slice(1), false)) mark(sections[0] && sections[0].id);
  else if (!location.hash && sections[0]) mark(sections[0].id);
})();
