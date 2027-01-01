var APP = (function() {

    function init() {
        APP.global.init();
    }

    return {
        init: init
    };

})(jQuery);

$(function() {
    I18N.init(APP.init);
});