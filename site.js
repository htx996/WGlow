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
    if (dialog.id === 'features') {
      const feature = target === dialog ? 'screen' : id;
      for (const option of dialog.querySelectorAll('[data-feature]')) {
        option.setAttribute('aria-pressed', String(option.dataset.feature === feature));
      }
      for (const figure of dialog.querySelectorAll('figure')) {
        figure.hidden = figure.id !== feature;
      }
    }
    if (!dialog.open) dialog.showModal();
    dialog.querySelector('.panel-body').scrollTop = 0;
  }

  for (const control of document.querySelectorAll('[data-panel], [data-feature]')) {
    control.addEventListener('click', event => {
      if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      showPanel(control.dataset.feature || control.dataset.panel);
    });
  }
  if (location.hash) showPanel(location.hash.slice(1));
}
