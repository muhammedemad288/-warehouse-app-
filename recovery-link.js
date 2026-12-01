document.addEventListener('DOMContentLoaded', () => {
  const link = document.createElement('a');
  link.href = './recovery.html';
  link.className = 'btn';
  link.style.textDecoration = 'none';

  const language = document.getElementById('authLanguageSelect');

  function updateLabel() {
    const labels = {
      ar: 'نسيت كلمة المرور؟',
      en: 'Forgot password?',
      zh: '忘记密码？'
    };
    link.textContent = labels[language.value] || labels.ar;
  }

  language.addEventListener('change', updateLabel);
  updateLabel();
  document.getElementById('loginForm').appendChild(link);
});
