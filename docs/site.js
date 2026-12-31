'use strict';

// Plain anchors and sections also work if this script fails to load.
if (typeof HTMLDialogElement !== 'undefined' && HTMLDialogElement.prototype.showModal) {
  for (const section of document.querySelectorAll('section.panel')) {
    const dialog = document.createElement('dialog');
    dialog.id = section.id;
    dialog.className = 'panel';
    dialog.setAttribute('aria-labelledby', section.getAttribute('aria-labelledby'));
    const body = document.createElement('div');
    body.className = 'panel-body';
    dialog.append(section.querySelector('.bar'), body);
    body.append(...section.childNodes);
    section.replaceWith(dialog);
    // Start at the heading so the close button is the first Tab stop.
    const heading = dialog.querySelector('h2');
    heading.tabIndex = -1;
    heading.autofocus = true;
    dialog.querySelector('.close').addEventListener('click', () => dialog.close());
    dialog.addEventListener('click', event => {
      if (event.target !== dialog) return;
      const {left, right, top, bottom} = dialog.getBoundingClientRect();
      if (event.clientX < left || event.clientX > right || event.clientY < top || event.clientY > bottom) {
        dialog.close();
      }
    });
  }

  function showPanel(id) {
    const target = document.getElementById(id);
    const dialog = target?.closest('dialog');
    if (!dialog) return;
    if (!dialog.open) dialog.showModal();
    const body = dialog.querySelector('.panel-body');
    body.scrollTop = 0;
    // Reveal a linked feature only when the list does not fit the viewport.
    if (target !== dialog && target.getBoundingClientRect().bottom > body.getBoundingClientRect().bottom) {
      body.scrollTop = target.getBoundingClientRect().top - body.getBoundingClientRect().top;
    }
  }

  for (const control of document.querySelectorAll('[data-panel]')) {
    control.addEventListener('click', event => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      showPanel(control.dataset.panel);
    });
  }
  if (location.hash) showPanel(location.hash.slice(1));
}
