#ifndef CLIENT_H
#define CLIENT_H

#include <QObject>

class QNetworkAccessManager;

class Client : public QObject
{
    Q_OBJECT
public:
    explicit Client(QObject *parent = nullptr);

    Q_INVOKABLE QString serverUrl() const;
    Q_INVOKABLE void setServerUrl(const QString &url);
    Q_INVOKABLE QString token() const;
    Q_INVOKABLE void setToken(const QString &token);

    // User font scale for the chat view (Settings → Font size). Persisted in
    // QSettings; live Q_PROPERTY so QML bindings re-evaluate on change.
    Q_PROPERTY(double fontScale READ fontScale WRITE setFontScale NOTIFY fontScaleChanged)
    double fontScale() const;
    void setFontScale(double scale);

    Q_INVOKABLE void fetchProjects();
    Q_INVOKABLE void fetchSessions(const QString &projectId);
    Q_INVOKABLE void fetchTranscript(const QString &projectId, const QString &sessionId, int limit);
    Q_INVOKABLE void testConnection();
    // `text` is the free-form instruction for the "No, tell the agent to do
    // something else" choice (empty for plain Allow/Deny). Defaulted so existing
    // 3-arg call sites keep compiling.
    Q_INVOKABLE void approveChoice(const QString &projectId, const QString &sessionId,
                                   const QString &choice, const QString &text = QString());

    // Send a prompt to the agent (M3b). POSTs to the bridge's /prompt route,
    // which drives Bionic's own UI over CDP: switch the desktop to the (projectId,
    // sessionId) session, focus the composer, insert the text, then click Send.
    // So the prompt lands in EXACTLY the session the caller names, regardless
    // of which session was previously active in the desktop app.
    Q_INVOKABLE void sendPrompt(const QString &projectId, const QString &sessionId, const QString &text);

    // Copy text to the system clipboard. Returns a status string:
    // "OK len=N" on success, or NO_APP / NO_CLIPBOARD / MISMATCH on failure.
    // Qt.clipboard is UNAVAILABLE in the SFOS 5.1 QML stack (evaluates to
    // undefined), so clipboard access goes through QGuiApplication::clipboard().
    Q_INVOKABLE QString copyToClipboard(const QString &text);

Q_SIGNALS:
    void fontScaleChanged();

    void projectsResult(bool ok, const QString &json, const QString &error);
    void sessionsResult(bool ok, const QString &json, const QString &error);
    void transcriptResult(bool ok, const QString &json, const QString &error);
    void healthResult(bool ok, const QString &json, const QString &error);
    void approveResult(bool ok, const QString &json, const QString &error);
    void promptResult(bool ok, const QString &json, const QString &error);

private:
    enum Endpoint { Projects, Sessions, Transcript, Health, Approve, Prompt };

    QNetworkAccessManager *m_manager;
    QString m_serverUrl;
    QString m_token;
    double m_fontScale;

    void doFetch(Endpoint endpoint, const QString &path);
    void doPost(Endpoint endpoint, const QString &path, const QByteArray &body);
    void emitResult(Endpoint endpoint, bool ok, const QString &json, const QString &error);
    static QString extractError(const QByteArray &body);
};

#endif // CLIENT_H
