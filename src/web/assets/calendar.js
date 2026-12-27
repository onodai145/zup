// zup: the pictures of the upload calendar, two at a time (Issue #38). A month has up to 124 of them: asked for all
// at once they pass MAX_REQUESTS_PER_IP behind a trusted proxy, and keep the image workers too busy to make
// thumbnails, so the originals would be sent. Without this script a day shows its count only.
(function () {
  'use strict';
  var waiting = Array.prototype.slice.call(document.querySelectorAll('.calendar img[data-src]'));

  function next() {
    var img = waiting.shift();
    if (!img) return;
    function done() {
      img.removeEventListener('load', done);
      img.removeEventListener('error', done);
      next();
    }
    img.addEventListener('load', done);
    img.addEventListener('error', done);
    img.src = img.getAttribute('data-src');
  }

  next();
  next();
}());
