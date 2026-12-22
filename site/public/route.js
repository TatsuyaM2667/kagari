// 文書のページを開いたとき、トップページが一瞬見えるのを防ぐ
if (location.pathname !== "/") document.documentElement.className = "doc";
