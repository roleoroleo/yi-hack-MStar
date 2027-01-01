// Interface language. English is the source language and lives in the pages.
// To add a language: add it to LANGUAGES and create js/lang/<code>.json.
var I18N = (function($) {

    var LANGUAGES = {
        "en": "English",
        "de": "Deutsch"
    };
    var texts = {};
    var current = "en";

    // Translates a text, keeping the white space around it
    function t(text) {
        var key = text.replace(/\s+/g, " ").trim();
        if (!texts.hasOwnProperty(key))
            return text;
        return text.match(/^\s*/)[0] + texts[key] + text.match(/\s*$/)[0];
    }

    // Translates all the texts below an element
    function translate(root) {
        if (current == "en")
            return;

        var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        while (walker.nextNode()) {
            var node = walker.currentNode;
            if (!/^(SCRIPT|STYLE|TEXTAREA)$/.test(node.parentNode.nodeName) && /\S/.test(node.nodeValue))
                node.nodeValue = t(node.nodeValue);
        }
        $(root).find("[title]").each(function() {
            this.title = t(this.title);
        });
        $(root).find('input[type="button"]').each(function() {
            this.value = t(this.value);
        });
    }

    // Saved choice first, then the languages of the browser
    function detect() {
        var wanted = [window.localStorage.getItem("language")].concat(navigator.languages || [navigator.language]);
        for (var i = 0; i < wanted.length; i++) {
            var code = (wanted[i] || "").substring(0, 2).toLowerCase();
            if (LANGUAGES.hasOwnProperty(code))
                return code;
        }
        return "en";
    }

    function initSwitcher() {
        var select = $("#language-switcher");
        for (var code in LANGUAGES)
            select.append($("<option>", { value: code, text: LANGUAGES[code] }));
        select.val(current);
        select.on("click", function(e) {
            e.stopPropagation();
        });
        select.on("change", function() {
            window.localStorage.setItem("language", select.val());
            window.location.reload();
        });
    }

    function init(done) {
        var code = detect();

        function ready() {
            document.documentElement.lang = current;
            translate(document.body);
            initSwitcher();
            done();
        }

        if (code == "en") {
            ready();
            return;
        }

        $.ajax({
            type: "GET",
            url: "js/lang/" + code + ".json",
            dataType: "json",
            success: function(data) {
                texts = data;
                current = code;
            },
            error: function(response) {
                console.log("error", response);
            },
            complete: ready
        });
    }

    return {
        init: init,
        t: t,
        translate: translate
    };

})(jQuery);

var _t = I18N.t;
