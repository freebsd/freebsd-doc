/*
BSD 2-Clause License

Copyright (c) 1994-2026, The FreeBSD Documentation Project
Copyright (c) 2026,      Vladlen Popolitov
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
*/

// FreeBSD light/dark theme override (persisted via localStorage).
// KEEP IN SYNC with:
//   - website/themes/beastie/layouts/_partials/site-head.html (inline pre-render theme script)
//   - website/content/en/cgi/cgi-style-responsive.pl (mirrored pre-render theme script & footer)
//   - website/themes/beastie/layouts/_partials/site-footer.html (#theme-switch button)
//   - website/themes/beastie/assets/styles/main.css (:root:has(meta[name="color-scheme"]))
// Contract: localStorage key 'color-scheme' ('light' | 'dark'; absent = system).
;(function () {
  const STORAGE_KEY = 'color-scheme';
  const meta = document.querySelector('meta[name="color-scheme"]');
  const button = document.getElementById('theme-switch');
  if (!meta || !button) return;

  const darkQuery = window.matchMedia('(prefers-color-scheme: dark)');

  function getStored() {
    try {
      const value = localStorage.getItem(STORAGE_KEY);
      return value === 'light' || value === 'dark' ? value : null;
    } catch (e) {
      return null;
    }
  }

  function applyScheme(stored) {
    meta.content = stored || 'light dark';
  }

  function getCurrentScheme() {
    if (meta.content === 'light' || meta.content === 'dark') {
      return meta.content;
    }
    return darkQuery.matches ? 'dark' : 'light';
  }

  applyScheme(getStored());

  // Drop the key used by the old checkbox toggle; its meaning was
  // inverted for dark-OS users, so it cannot be migrated reliably.
  try {
    localStorage.removeItem('theme-preference');
  } catch (e) {}

  button.addEventListener('click', function () {
    const systemScheme = darkQuery.matches ? 'dark' : 'light';
    const targetScheme = getCurrentScheme() === 'dark' ? 'light' : 'dark';
    const nextStored = targetScheme === systemScheme ? null : targetScheme;

    applyScheme(nextStored);
    try {
      if (nextStored) {
        localStorage.setItem(STORAGE_KEY, nextStored);
      } else {
        localStorage.removeItem(STORAGE_KEY);
      }
    } catch (e) {}
  });

  window.addEventListener('storage', function (event) {
    if (event.key === STORAGE_KEY || event.key === null) {
      applyScheme(getStored());
    }
  });

  window.addEventListener('pageshow', function (event) {
    if (event.persisted) {
      applyScheme(getStored());
    }
  });
})();
