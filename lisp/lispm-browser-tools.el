;;; lispm-browser-tools.el --- LispM's agents inspect and drive LispM Browser  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Ryan.K

;; Author: Ryan.K
;; URL: https://github.com/LispMachineLab/lispm-browser
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU Affero General Public License as published
;; by the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU Affero General Public License for more details.

;; You should have received a copy of the GNU Affero General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Tools for LispM Agent to inspect and drive the user's live LispM Browser
;; tabs: list and switch tabs, open URLs or local files, read rendered page
;; text and numbered interactive elements, click/fill/type/select/scroll in
;; the live DOM, run JavaScript, search history and bookmarks, bookmark
;; pages, and inspect or trigger Chrome extensions.
;;
;; `lispm-browser.el' loads this file once `lispm-tools' is loaded.  Every
;; tool is deferred so agents discover them via `search_tools' with terms
;; like "browser", "tab", "webkit", "bookmark", "history" or "extensions".

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'lispm-tools)
(require 'lispm-browser)
(require 'lispm-browser-places)
(require 'lispm-browser-extensions)

(declare-function xwidget-at "xwidget" (pos))

;;;; Conditions and configuration

(define-error 'lispm-browser-tools-error "LispM Browser tool error")
(define-error 'lispm-browser-tools-unavailable
              "LispM Browser is unavailable"
              'lispm-browser-tools-error)
(define-error 'lispm-browser-tools-no-tab
              "No matching browser tab"
              'lispm-browser-tools-error)
(define-error 'lispm-browser-tools-timeout
              "Browser script timed out"
              'lispm-browser-tools-error)

(defcustom lispm-browser-tools-script-timeout 15
  "Seconds to wait for a WebKit page script callback before timing out."
  :type 'number
  :group 'lispm-browser)

(defconst lispm-browser-tools-default-max-chars 16000
  "Default maximum characters of page text returned by `browser_read'.")

;;;; Pure helpers

(defun lispm-browser-tools--require-available ()
  "Signal `lispm-browser-tools-unavailable' unless WebKit pages can run."
  (unless (lispm-browser-available-p)
    (signal 'lispm-browser-tools-unavailable
            (list (if (featurep 'xwidget-internal)
                      "WebKit pages require a graphical display"
                    "This Emacs was built without xwidgets")))))

(defun lispm-browser-tools--tab-match-p (buffer query)
  "Return non-nil when BUFFER's title or URL matches QUERY."
  (let ((needle (downcase query))
        (title (downcase (or (lispm-browser-title buffer) "")))
        (uri (downcase (or (lispm-browser-uri buffer) ""))))
    (or (string-search needle title)
        (string-search needle uri))))

(defun lispm-browser-tools-resolve-tab (&optional tab)
  "Resolve TAB to a live tab buffer, or signal `lispm-browser-tools-no-tab'.
TAB may be nil (shown tab, else first tab), a 1-based integer index,
a numeric string, or a title/URL substring."
  (let ((tabs (lispm-browser-tabs)))
    (unless tabs
      (signal 'lispm-browser-tools-no-tab
              '("No browser tab is open; open one with browser_open")))
    (cond
     ((null tab)
      (or (and (memq (lispm-browser-shown-buffer) tabs)
               (lispm-browser-shown-buffer))
          (car tabs)))
     ((integerp tab)
      (or (and (>= tab 1) (nth (1- tab) tabs))
          (signal 'lispm-browser-tools-no-tab
                  (list (format "Tab #%d does not exist (%d open)" tab (length tabs))))))
     ((and (stringp tab) (string-match-p "\\`[0-9]+\\'" (string-trim tab)))
      (lispm-browser-tools-resolve-tab (string-to-number (string-trim tab))))
     ((and (stringp tab) (not (string-empty-p (string-trim tab))))
      (or (seq-find (lambda (buf)
                      (lispm-browser-tools--tab-match-p buf (string-trim tab)))
                    tabs)
          (signal 'lispm-browser-tools-no-tab
                  (list (format "No open tab matches %S" tab)))))
     (t
      (signal 'lispm-browser-tools-no-tab
              (list (format "Invalid tab specifier: %S" tab)))))))

(defun lispm-browser-tools-describe-tabs ()
  "Return a plain-text summary of all open `lispm-browser' tabs."
  (let* ((tabs (lispm-browser-tabs))
         (shown (lispm-browser-shown-buffer))
         (nav (lispm-browser-navigation-state)))
    (if (null tabs)
        (format "No tabs open (available: %s)."
                (if (lispm-browser-available-p) "yes" "no"))
      (concat
       (mapconcat
        (lambda (pair)
          (pcase-let ((`(,idx . ,buf) pair))
            (format "[%d]%s %s — %s"
                    idx
                    (if (eq buf shown) "*" " ")
                    (or (lispm-browser-title buf) "(untitled)")
                    (or (lispm-browser-uri buf) "(no URL)"))))
        (cl-loop for buf in tabs for idx from 1 collect (cons idx buf))
        "\n")
       (when nav
         (format "\nNavigation: back=%s forward=%s loading=%s"
                 (if (plist-get nav :back) "yes" "no")
                 (if (plist-get nav :forward) "yes" "no")
                 (if (plist-get nav :loading) "yes" "no")))))))

(defun lispm-browser-tools-format-places (kind &optional query limit)
  "Format history and/or bookmarks matching QUERY, up to LIMIT entries.
KIND is \"history\", \"bookmarks\", or \"both\"."
  (let* ((max-items (max 1 (or limit 30)))
         (needle (and (stringp query) (not (string-empty-p (string-trim query)))
                      (downcase (string-trim query))))
         (sections nil))
    (when (member kind '("bookmarks" "both"))
      (let* ((all (lispm-browser-bookmarks))
             (matched (if needle
                          (seq-filter (lambda (bm)
                                        (or (string-search needle (downcase (or (car bm) "")))
                                            (string-search needle (downcase (or (cdr bm) "")))))
                                      all)
                        all))
             (shown (seq-take matched max-items)))
        (push (concat "Bookmarks (" (number-to-string (length shown))
                      "/" (number-to-string (length matched)) "):\n"
                      (if shown
                          (mapconcat (lambda (bm)
                                       (format "- %s — %s" (car bm) (cdr bm)))
                                     shown "\n")
                        "(none)"))
              sections)))
    (when (member kind '("history" "both"))
      (let* ((all (lispm-browser-history))
             (matched (if needle
                          (seq-filter (lambda (entry)
                                        (or (string-search needle (downcase (or (nth 0 entry) "")))
                                            (string-search needle (downcase (or (nth 1 entry) "")))))
                                      all)
                        all))
             (shown (seq-take matched max-items)))
        (push (concat "History (" (number-to-string (length shown))
                      "/" (number-to-string (length matched)) "):\n"
                      (if shown
                          (mapconcat (lambda (entry)
                                       (format "- %s — %s"
                                               (or (nth 1 entry) (nth 0 entry))
                                               (nth 0 entry)))
                                     shown "\n")
                        "(none)"))
              sections)))
    (string-join (nreverse sections) "\n\n")))

;;;; JavaScript bridges (always returning a JSON string for macOS WebKit)

(defconst lispm-browser-tools--snapshot-js
  "(function () {
  var CLICKABLE = 'a[href], button, input:not([type=hidden]), textarea, select, summary, ' +
    '[role=button], [role=link], [role=checkbox], [role=radio], [role=tab], [role=menuitem], ' +
    '[contenteditable=\"\"], [contenteditable=true]';
  var FIELD = /^(text|search|email|url|tel|password|number|date|datetime-local|month|week|time|)$/;
  var els = [];
  var items = [];
  document.querySelectorAll(CLICKABLE).forEach(function (el) {
    if (el.disabled) return;
    var r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2) return;
    var st = getComputedStyle(el);
    if (st.visibility === 'hidden' || st.display === 'none' || +st.opacity === 0) return;
    var tag = el.tagName;
    var kind = (tag === 'TEXTAREA' || el.isContentEditable) ? 'field'
      : (tag === 'INPUT' && FIELD.test((el.getAttribute('type') || '').toLowerCase())) ? 'field'
      : (tag === 'SELECT') ? 'select'
      : (tag === 'A' && el.href) ? 'link' : 'button';
    var label = (el.getAttribute('aria-label') || el.getAttribute('placeholder') ||
      el.innerText || el.value || el.title || '').replace(/\\s+/g, ' ').trim().slice(0, 80);
    els.push(el);
    items.push({
      id: els.length,
      kind: kind,
      label: label,
      href: kind === 'link' ? (el.href || '') : '',
      value: (kind === 'field' || kind === 'select') ? String(el.value || '').slice(0, 80) : ''
    });
  });
  window.__lmb_els = els;
  var text = (document.body ? (document.body.innerText || '') : '').replace(/\\n{3,}/g, '\\n\\n').trim();
  return JSON.stringify({
    ok: true,
    title: document.title || '',
    url: location.href || '',
    text: text,
    elements: items.slice(0, 120)
  });
})()"
  "JavaScript capturing readable text and numbered interactive elements.")

(defun lispm-browser-tools--eval-wrapper (script)
  "Wrap JavaScript SCRIPT so it always returns a JSON envelope string."
  (format "(function () {
  try {
    var __v = (function () { return (%s); })();
    return JSON.stringify({ok: true, value: __v === undefined ? null : __v});
  } catch (__e1) {
    try {
      var __v2 = (function () { %s })();
      return JSON.stringify({ok: true, value: __v2 === undefined ? null : __v2});
    } catch (__e2) {
      return JSON.stringify({ok: false, error: String(__e2 && __e2.message ? __e2.message : __e2)});
    }
  }
})()" script script))

(defun lispm-browser-tools--act-script (action target value)
  "Build JavaScript performing ACTION on TARGET with VALUE."
  (let ((payload (json-serialize
                  (list (cons 'action action)
                        (cons 'target (or target ""))
                        (cons 'value (or value ""))))))
    (format "(function (cfg) {
  function resolve(t) {
    if (!t) return null;
    if (/^[0-9]+$/.test(t)) {
      var arr = window.__lmb_els || [];
      return arr[parseInt(t, 10) - 1] || null;
    }
    try { return document.querySelector(t); } catch (e) { return null; }
  }
  try {
    var a = cfg.action, t = cfg.target, v = cfg.value;
    if (a === 'scroll') {
      var el = t ? resolve(t) : null;
      var scroller = el || document.scrollingElement || document.documentElement;
      if (v === 'top') scroller.scrollTop = 0;
      else if (v === 'bottom') scroller.scrollTop = scroller.scrollHeight;
      else if (v === 'up') scroller.scrollBy(0, -Math.round(innerHeight * 0.8));
      else if (v === 'down' || !v) scroller.scrollBy(0, Math.round(innerHeight * 0.8));
      else scroller.scrollBy(0, parseInt(v, 10) || 400);
      return JSON.stringify({ok: true, note: 'Scrolled ' + (v || 'down'), url: location.href, title: document.title});
    }
    var el = resolve(t);
    if (!el && a !== 'press') {
      return JSON.stringify({ok: false, error: 'Target not found: ' + t});
    }
    if (el) el.scrollIntoView({block: 'nearest', inline: 'nearest'});
    if (a === 'click') {
      el.focus && el.focus();
      el.click();
      return JSON.stringify({ok: true, note: 'Clicked ' + t, url: location.href, title: document.title});
    }
    if (a === 'fill' || a === 'type') {
      el.focus();
      if (el.isContentEditable) {
        el.textContent = (a === 'fill') ? v : (el.textContent + v);
      } else {
        el.value = (a === 'fill') ? v : (String(el.value || '') + v);
      }
      el.dispatchEvent(new Event('input', {bubbles: true}));
      el.dispatchEvent(new Event('change', {bubbles: true}));
      return JSON.stringify({ok: true, note: (a === 'fill' ? 'Filled ' : 'Typed into ') + t, url: location.href, title: document.title});
    }
    if (a === 'select') {
      var opts = Array.from(el.options || []);
      var opt = opts.find(function (o) { return o.value === v || o.text.trim() === v; });
      if (!opt) return JSON.stringify({ok: false, error: 'Option not found: ' + v});
      el.value = opt.value;
      el.dispatchEvent(new Event('change', {bubbles: true}));
      return JSON.stringify({ok: true, note: 'Selected ' + opt.text.trim(), url: location.href, title: document.title});
    }
    if (a === 'press') {
      var active = el || document.activeElement || document.body;
      var key = v || 'Enter';
      active.dispatchEvent(new KeyboardEvent('keydown', {key: key, bubbles: true, cancelable: true}));
      active.dispatchEvent(new KeyboardEvent('keyup', {key: key, bubbles: true}));
      if (key === 'Enter' && active.form) {
        if (active.form.requestSubmit) active.form.requestSubmit();
        else active.form.submit();
      }
      return JSON.stringify({ok: true, note: 'Pressed ' + key, url: location.href, title: document.title});
    }
    return JSON.stringify({ok: false, error: 'Unknown action: ' + a});
  } catch (err) {
    return JSON.stringify({ok: false, error: String(err && err.message ? err.message : err)});
  }
})(%s)" payload)))

(defun lispm-browser-tools-format-snapshot (raw &optional start max-chars include-links)
  "Format RAW JSON snapshot string for the model.
START is the 0-based text offset, MAX-CHARS caps text length, and
INCLUDE-LINKS controls whether interactive elements are appended."
  (let* ((data (json-parse-string raw :object-type 'alist :array-type 'list))
         (title (or (alist-get 'title data) ""))
         (url (or (alist-get 'url data) ""))
         (text (or (alist-get 'text data) ""))
         (elements (alist-get 'elements data))
         (offset (max 0 (or start 0)))
         (limit (max 200 (or max-chars lispm-browser-tools-default-max-chars)))
         (total (length text))
         (end (min total (+ offset limit)))
         (chunk (if (< offset total) (substring text offset end) "")))
    (concat
     (format "Title: %s\nURL: %s\n" title url)
     (if (> total limit)
         (format "Text (%d..%d of %d chars):\n%s\n" offset end total chunk)
       (format "Text:\n%s\n" chunk))
     (when (and include-links elements)
       (concat
        "\nInteractive elements:\n"
        (mapconcat
         (lambda (item)
           (let ((id (alist-get 'id item))
                 (kind (alist-get 'kind item))
                 (label (or (alist-get 'label item) ""))
                 (href (or (alist-get 'href item) ""))
                 (val (or (alist-get 'value item) "")))
             (concat (format "[%d] %s %S" id kind label)
                     (unless (string-empty-p val) (format " (value=%S)" val))
                     (unless (string-empty-p href) (format " -> %s" href)))))
         elements "\n"))))))

;;;; Async WebKit script boundary

(defun lispm-browser-tools--run-in-tab (tab script callback)
  "Run JavaScript SCRIPT in TAB's WebKit view; call CALLBACK with (RESULT ERROR-P)."
  (let* ((buf (lispm-browser-tools-resolve-tab tab))
         (xwidget (with-current-buffer buf (xwidget-at (point-min)))))
    (unless xwidget
      (signal 'lispm-browser-tools-no-tab
              (list (format "Tab %s has no WebKit view" (buffer-name buf)))))
    (let ((settled nil)
          (timer nil))
      (setq timer
            (run-at-time
             lispm-browser-tools-script-timeout nil
             (lambda ()
               (unless settled
                 (setq settled t)
                 (funcall callback
                          (format "Timed out after %ss waiting for page script"
                                  lispm-browser-tools-script-timeout)
                          t)))))
      (lispm-browser-run-script
       xwidget script
       (lambda (value)
         (unless settled
           (setq settled t)
           (when (timerp timer) (cancel-timer timer))
           (funcall callback value nil)))))))

;;;; Tools

(lispm-deftool browser_tabs ()
  "List all open tabs in LispM Browser with their 1-based index, active marker (*), title, URL and navigation state."
  :deferred t
  :keywords '("browser" "tabs" "webkit" "url" "lispm-browser")
  (lispm-browser-tools-describe-tabs))

(lispm-deftool browser_open ((url string "URL, search query, or local file path (/... or ~/...) to open.")
                             (new_tab boolean "When true, open in a new tab instead of the current tab." :optional t))
  "Open a URL, search query or local file (PDF, HTML, image) in LispM Browser so the user sees it."
  :permission web
  :deferred t
  :keywords '("browser" "open" "url" "navigate" "file" "pdf" "webkit")
  (lispm-browser-tools--require-available)
  (let ((resolved (lispm-browser-input-url url)))
    (lispm-browser-open-url resolved (and new_tab (not (eq new_tab :false))))
    (format "Opened %s%s." resolved
            (if (and new_tab (not (eq new_tab :false))) " in a new tab" ""))))

(lispm-deftool browser_tab ((action string "Tab or navigation action to perform."
                                    :enum ("select" "close" "next" "previous"
                                           "back" "forward" "reload" "stop" "home"))
                            (tab string "Optional 1-based tab index or title/URL substring (for select or close)."
                                 :optional t))
  "Switch, close or navigate tabs in LispM Browser."
  :permission read
  :deferred t
  :keywords '("browser" "tab" "select" "close" "back" "forward" "reload" "navigate")
  (pcase action
    ("select"
     (let ((buf (lispm-browser-tools-resolve-tab tab)))
       (lispm-browser-select-tab buf)
       (format "Selected tab: %s — %s"
               (lispm-browser-title buf) (or (lispm-browser-uri buf) ""))))
    ("close"
     (let* ((buf (lispm-browser-tools-resolve-tab tab))
            (title (lispm-browser-title buf)))
       (lispm-browser-close-tab buf)
       (format "Closed tab: %s" title)))
    ("next" (lispm-browser-next-tab) (lispm-browser-tools-describe-tabs))
    ("previous" (lispm-browser-previous-tab) (lispm-browser-tools-describe-tabs))
    ("back" (lispm-browser-back) "Navigated back.")
    ("forward" (lispm-browser-forward) "Navigated forward.")
    ("reload" (lispm-browser-reload) "Reloading page.")
    ("stop" (lispm-browser-stop) "Stopped loading.")
    ("home" (lispm-browser-home) (format "Navigating to %s." lispm-browser-home-url))
    (_ (error "Unknown browser_tab action: %s" action))))

(lispm-deftool browser_read ((tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                  :optional t)
                             (start integer "Optional 0-based character offset for paginating long pages."
                                    :optional t)
                             (max_chars integer "Maximum characters of page text to return (default 16000)."
                                        :optional t)
                             (include_links boolean "Include numbered interactive elements (default true)."
                                            :optional t))
  "Read the live rendered page in a LispM Browser tab: its title, URL, readable text and numbered interactive elements for `browser_act'."
  :permission read
  :deferred t
  :async t
  :keywords '("browser" "read" "dom" "page" "text" "links" "inspect" "webkit")
  (let ((want-links (not (eq include_links :false))))
    (lispm-browser-tools--run-in-tab
     tab lispm-browser-tools--snapshot-js
     (lambda (result err)
       (if err
           (funcall done result t)
         (condition-case parse-err
             (funcall done (lispm-browser-tools-format-snapshot
                            (format "%s" result) start max_chars want-links))
           (error (funcall done (error-message-string parse-err) t))))))))

(lispm-deftool browser_act ((action string "DOM interaction to perform."
                                    :enum ("click" "fill" "type" "select" "scroll" "press"))
                            (target string "Element number from `browser_read' (e.g. \"3\") or CSS selector (optional for scroll/press)."
                                    :optional t)
                            (value string "Text for fill/type, option for select, direction/pixels for scroll, or key name for press."
                                   :optional t)
                            (tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                 :optional t))
  "Interact with the live DOM of a LispM Browser tab: click, fill, type, select, scroll or press keys."
  :permission web
  :deferred t
  :async t
  :keywords '("browser" "click" "fill" "type" "scroll" "interact" "dom" "form")
  (lispm-browser-tools--run-in-tab
   tab (lispm-browser-tools--act-script action target value)
   (lambda (result err)
     (if err
         (funcall done result t)
       (condition-case parse-err
           (let* ((data (json-parse-string (format "%s" result) :object-type 'alist))
                  (ok (eq (alist-get 'ok data) t)))
             (if ok
                 (funcall done (format "%s\nTitle: %s\nURL: %s"
                                       (or (alist-get 'note data) "Done")
                                       (or (alist-get 'title data) "")
                                       (or (alist-get 'url data) "")))
               (funcall done (or (alist-get 'error data) "Action failed") t)))
         (error (funcall done (error-message-string parse-err) t)))))))

(lispm-deftool browser_eval ((script string "JavaScript expression or statements to evaluate in the tab.")
                             (tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                  :optional t))
  "Evaluate JavaScript in a live LispM Browser tab and return its JSON-serialized value."
  :permission web
  :deferred t
  :async t
  :keywords '("browser" "eval" "javascript" "js" "dom" "webkit")
  (lispm-browser-tools--run-in-tab
   tab (lispm-browser-tools--eval-wrapper script)
   (lambda (result err)
     (if err
         (funcall done result t)
       (condition-case parse-err
           (let* ((data (json-parse-string (format "%s" result) :object-type 'alist))
                  (ok (eq (alist-get 'ok data) t)))
             (if ok
                 (funcall done (json-serialize (alist-get 'value data)))
               (funcall done (or (alist-get 'error data) "JavaScript error") t)))
         (error (funcall done (error-message-string parse-err) t)))))))

(lispm-deftool browser_places ((kind string "Which places to query."
                                     :enum ("both" "history" "bookmarks")
                                     :optional t)
                               (query string "Optional substring filter on title or URL."
                                      :optional t)
                               (limit integer "Maximum entries per section (default 30)."
                                      :optional t))
  "Search or list LispM Browser's browsing history and Emacs browser bookmarks."
  :permission read
  :deferred t
  :keywords '("browser" "history" "bookmarks" "places" "search")
  (lispm-browser-tools-format-places (or kind "both") query limit))

(lispm-deftool browser_bookmark ((tab string "Optional 1-based tab index or title/URL substring; defaults to the shown tab."
                                      :optional t))
  "Save a LispM Browser tab as an Emacs bookmark."
  :permission write
  :deferred t
  :keywords '("browser" "bookmark" "save")
  (let* ((buf (lispm-browser-tools-resolve-tab tab))
         (uri (lispm-browser-uri buf))
         (title (lispm-browser-title buf)))
    (lispm-browser-add-bookmark buf)
    (format "Bookmarked %s - %s" title (or uri ""))))

(lispm-deftool browser_extensions ((action string "Extension action (default list)."
                                           :enum ("list" "open_page" "open_store" "press")
                                           :optional t)
                                   (id string "Extension ID (required when action is press)."
                                       :optional t))
  "List installed Chrome extensions in LispM Browser, open the extensions page or Chrome Web Store, or press an extension's toolbar button (macOS 15.4+)."
  :permission web
  :class (lambda (action _id) (if (equal action "press") 'web 'read))
  :deferred t
  :keywords '("browser" "extensions" "chrome" "wallet" "webext")
  (pcase (or action "list")
    ("list"
     (let ((exts (lispm-browser-extensions-installed)))
       (if (null exts)
           "No Chrome extensions installed (or unsupported on this platform)."
         (mapconcat
          (lambda (ext)
            (format "- %s (id=%s, enabled=%s, pinned=%s%s)"
                    (or (plist-get ext :name) "(unnamed)")
                    (or (plist-get ext :id) "?")
                    (if (plist-get ext :enabled) "yes" "no")
                    (if (plist-get ext :pinned) "yes" "no")
                    (if-let* ((badge (plist-get ext :badge))
                              ((not (string-empty-p badge))))
                        (format ", badge=%s" badge)
                      "")))
          exts "\n"))))
    ("open_page" (lispm-browser-extensions) "Opened lispm://extensions.")
    ("open_store" (lispm-browser-extensions-store) "Opened Chrome Web Store.")
    ("press"
     (unless (and id (not (string-empty-p id)))
       (error "Extension id is required for action \"press\""))
     (lispm-browser-extensions-press id)
     (format "Pressed extension %s." id))
    (_ (error "Unknown browser_extensions action: %s" action))))

(provide 'lispm-browser-tools)
;;; lispm-browser-tools.el ends here
