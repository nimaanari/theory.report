function showHeadlines(){
  $('.tr-article').prop('open', false);
}

function showFullText() {
  $('.tr-article-summary').toggle(true);
  $('.tr-article-snippet').toggle(false);
  $('.tr-article').prop('open', true);
  $('.tr-paper').prop('open', true);
}

function showSnippets() {
  $('.tr-article-summary').toggle(false);
  $('.tr-article-snippet').toggle(true);
  $('.tr-article').prop('open', true);
  $('.tr-paper').prop('open', false);
}

function setAbstracts(open) {
  return function(event) {
    event.preventDefault();
    $(this).closest('.tr-digest').find('.tr-paper').prop('open', open);
  };
}

function togglePanel(){
  $('.tr-articles').toggleClass('tr-shrink', this.open);
}

$(document).ready( function() {
  jQuery("time.timeago").timeago();
  
  $('details.tr-panel').on('toggle', togglePanel);

  $('#tr-show-headlines').click(showHeadlines);
  $('#tr-show-fulltext').click(showFullText);
  $('#tr-show-snippets').click(showSnippets);
  $('.tr-digest-expand').click(setAbstracts(true));
  $('.tr-digest-collapse').click(setAbstracts(false));

  if (window.matchMedia('(max-width: 767px)').matches){
    $('details.tr-panel').prop('open', false);
  }
});

