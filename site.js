'use strict';

const toggle = document.querySelector('.toggle');
toggle.addEventListener('click', () => {
  const enabled = toggle.getAttribute('aria-checked') !== 'true';
  toggle.setAttribute('aria-checked', String(enabled));
  toggle.closest('.stage').classList.toggle('off', !enabled);
});

for (const button of document.querySelectorAll('[data-panel], [data-feature]')) {
  button.addEventListener('click', () => {
    const feature = button.dataset.feature;
    const dialog = document.getElementById(feature ? 'features' : button.dataset.panel);
    if (feature) {
      for (const option of dialog.querySelectorAll('[data-feature]')) {
        option.setAttribute('aria-pressed', String(option.dataset.feature === feature));
      }
      for (const figure of dialog.querySelectorAll('figure')) {
        figure.hidden = figure.id !== feature;
      }
    }
    if (!dialog.open) dialog.showModal();
    dialog.scrollTop = 0;
  });
}
for (const dialog of document.querySelectorAll('dialog')) {
  dialog.querySelector('.close').addEventListener('click', () => dialog.close());
  dialog.addEventListener('click', event => {
    if (event.target !== dialog) return;
    const {left, right, top, bottom} = dialog.getBoundingClientRect();
    if (event.clientX < left || event.clientX > right || event.clientY < top || event.clientY > bottom) {
      dialog.close();
    }
  });
}
