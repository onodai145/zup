// zup: the uploader on the account page. Plain DOM calls only: every value from the
// server or the user goes in through textContent, and a result link is only made for http(s) URLs.
(function () {
  'use strict';
  var root = document.getElementById('uploader');
  var keyField = document.getElementById('apikey');
  var input = document.getElementById('files');
  var drop = document.getElementById('drop');
  var list = document.getElementById('results');
  if (!root || !keyField || !input || !drop || !list) return;

  var uploadUrl = root.getAttribute('data-upload-url');
  var maxBytes = parseInt(root.getAttribute('data-max-bytes'), 10) || 0;

  function addRow(file) {
    var li = document.createElement('li');
    var name = document.createElement('div');
    name.textContent = file.name;
    var bar = document.createElement('progress');
    bar.max = 100;
    bar.value = 0;
    var status = document.createElement('div');
    li.appendChild(name);
    li.appendChild(bar);
    li.appendChild(status);
    list.appendChild(li);
    return { li: li, bar: bar, status: status };
  }

  function fail(row, text) {
    row.bar.hidden = true;
    row.status.textContent = text;
    row.status.className = 'notice-error';
  }

  function showResult(row, xhr) {
    var body = null;
    try { body = JSON.parse(xhr.responseText); } catch (e) { body = null; }
    if (xhr.status === 201 && body && typeof body.url === 'string' && /^https?:\/\//i.test(body.url)) {
      row.bar.hidden = true;
      var a = document.createElement('a');
      a.href = body.url;
      a.textContent = body.url;
      a.target = '_blank';
      a.rel = 'noopener noreferrer';
      row.status.appendChild(a);
      return;
    }
    if (Array.isArray(body) && body.length > 0) {
      fail(row, body.join(' '));
      return;
    }
    fail(row, 'Upload failed (HTTP ' + xhr.status + ').');
  }

  function send(file, row, done) {
    var form = new FormData();
    form.append('key', keyField.value);
    form.append('file', file, file.name);
    var xhr = new XMLHttpRequest();
    xhr.open('POST', uploadUrl);
    xhr.upload.onprogress = function (e) {
      if (e.lengthComputable) row.bar.value = Math.round((e.loaded / e.total) * 100);
    };
    xhr.onload = function () { showResult(row, xhr); };
    xhr.onerror = function () { fail(row, 'The upload could not be sent.'); };
    xhr.onloadend = done;
    xhr.send(form);
  }

  // One upload at a time. The server counts an upload that is under way against UPLOAD_FAILURE_LIMIT until it has
  // seen that the key is good, so files sent all at once would be refused past that number.
  var queue = [];
  var sending = false;

  function sendNext() {
    if (sending || queue.length === 0) return;
    var next = queue.shift();
    sending = true;
    send(next.file, next.row, function () {
      sending = false;
      sendNext();
    });
  }

  function sendAll(files) {
    for (var i = 0; i < files.length; i++) {
      var row = addRow(files[i]);
      if (maxBytes > 0 && files[i].size > maxBytes) fail(row, 'This file exceeds the max upload size.');
      else queue.push({ file: files[i], row: row });
    }
    sendNext();
  }

  drop.addEventListener('click', function () { input.click(); });
  drop.addEventListener('keydown', function (e) {
    if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); input.click(); }
  });
  drop.addEventListener('dragover', function (e) { e.preventDefault(); drop.classList.add('over'); });
  drop.addEventListener('dragleave', function () { drop.classList.remove('over'); });
  drop.addEventListener('drop', function (e) {
    e.preventDefault();
    drop.classList.remove('over');
    if (e.dataTransfer && e.dataTransfer.files) sendAll(e.dataTransfer.files);
  });
  input.addEventListener('change', function () {
    sendAll(input.files);
    input.value = '';
  });
  root.hidden = false;
})();
