#include "client.h"

#include <QJsonDocument>
#include <QJsonObject>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QNetworkRequest>
#include <QSettings>
#include <QDebug>
#include <QCoreApplication>
#include <QGuiApplication>
#include <QClipboard>
#include <QTimer>

// Request timeouts. Qt 5.6 has NO QNetworkRequest::setTimeout and
// QNetworkAccessManager has no default timeout: if the bridge accepts a
// connection but never answers (e.g. its CDP call is wedged), the UI would
// sit in "Sending…" / spinner forever. These bounds guarantee the user always
// gets a result — success, or a clear "timed out" error.
// POSTs are generous on purpose: the bridge drives Bionic's UI over CDP
// (session switch + typing + submit), which legitimately takes seconds.
static const int BRC_GET_TIMEOUT_MS = 25 * 1000;
static const int BRC_POST_TIMEOUT_MS = 90 * 1000;

Client::Client(QObject *parent)
    : QObject(parent)
    , m_manager(new QNetworkAccessManager(this))
{
    QSettings settings;
    // No default URL: the bridge host differs per user (LAN IP or Tailscale
    // IP). An empty URL makes the app report "No server configured" until the
    // user enters one in Settings — and keeps no personal IP in the binary.
    m_serverUrl = settings.value(QStringLiteral("serverUrl")).toString();
    m_token = settings.value(QStringLiteral("token")).toString();
    // Font scale for the chat view; default 1.0, clamp to a sane range so a
    // hand-edited settings file can't produce unreadable text.
    double fs = settings.value(QStringLiteral("fontScale"), 1.0).toDouble();
    m_fontScale = (fs < 0.5) ? 0.5 : ((fs > 2.0) ? 2.0 : fs);
    qInfo().noquote() << QStringLiteral("[BRC] settings file: %1")
                       .arg(settings.fileName().toLocal8Bit().constData());
    qInfo().noquote() << QStringLiteral("[BRC] org=%1 app=%2 serverUrl=%3 tokenLen=%4 allKeys=%5")
                       .arg(QCoreApplication::organizationName())
                       .arg(QCoreApplication::applicationName())
                       .arg(m_serverUrl)
                       .arg(m_token.length())
                       .arg(settings.allKeys().join(","));
}

QString Client::serverUrl() const
{
    return m_serverUrl;
}

void Client::setServerUrl(const QString &url)
{
    QString normalized = url.trimmed();
    while (normalized.endsWith(QLatin1Char('/')))
        normalized.chop(1);
    if (normalized.isEmpty() || normalized == m_serverUrl)
        return;
    m_serverUrl = normalized;
    QSettings().setValue(QStringLiteral("serverUrl"), m_serverUrl);
}

QString Client::token() const
{
    return m_token;
}

void Client::setToken(const QString &token)
{
    const QString normalized = token.trimmed();
    if (normalized == m_token)
        return;
    m_token = normalized;
    QSettings().setValue(QStringLiteral("token"), m_token);
}

double Client::fontScale() const
{
    return m_fontScale;
}

void Client::setFontScale(double scale)
{
    const double clamped = (scale < 0.5) ? 0.5 : ((scale > 2.0) ? 2.0 : scale);
    if (qAbs(clamped - m_fontScale) < 0.0001)
        return;
    m_fontScale = clamped;
    QSettings().setValue(QStringLiteral("fontScale"), m_fontScale);
    Q_EMIT fontScaleChanged();
}

void Client::fetchProjects()
{
    doFetch(Projects, QStringLiteral("/v1/projects"));
}

void Client::fetchSessions(const QString &projectId)
{
    doFetch(Sessions, QStringLiteral("/v1/projects/") + projectId + QStringLiteral("/sessions"));
}

void Client::fetchTranscript(const QString &projectId, const QString &sessionId, int limit)
{
    doFetch(Transcript, QStringLiteral("/v1/projects/") + projectId
            + QStringLiteral("/sessions/") + sessionId
            + QStringLiteral("/transcript?limit=") + QString::number(limit));
}

void Client::testConnection()
{
    doFetch(Health, QStringLiteral("/v1/health"));
}

void Client::approveChoice(const QString &projectId, const QString &sessionId, const QString &choice, const QString &text)
{
    QJsonObject payload{{ QStringLiteral("choice"), choice }};
    if (!text.trimmed().isEmpty())
        payload.insert(QStringLiteral("text"), text.trimmed());
    const QByteArray body = QJsonDocument(payload).toJson(QJsonDocument::Compact);
    doPost(Approve, QStringLiteral("/v1/projects/") + projectId
             + QStringLiteral("/sessions/") + sessionId
             + QStringLiteral("/approve"), body);
}

void Client::sendPrompt(const QString &projectId, const QString &sessionId, const QString &text)
{
    const QJsonObject payload{{ QStringLiteral("text"), text }};
    const QByteArray body = QJsonDocument(payload).toJson(QJsonDocument::Compact);
    doPost(Prompt, QStringLiteral("/v1/projects/") + projectId
             + QStringLiteral("/sessions/") + sessionId
             + QStringLiteral("/prompt"), body);
}

QString Client::copyToClipboard(const QString &text)
{
    // QGuiApplication::clipboard() is a static returning QClipboard* (there is
    // NO QGuiApplication::instance() override in this Qt build — it inherits
    // QCoreApplication::instance() which yields the wrong base type).
    QClipboard *cb = QGuiApplication::clipboard();
    if (!cb) {
        qInfo().noquote() << QStringLiteral("[BRC] copyToClipboard: NO_CLIPBOARD");
        return QStringLiteral("NO_CLIPBOARD");
    }
    cb->setText(text);
    const QString back = cb->text();
    const bool okc = (back == text);
    qInfo().noquote() << QStringLiteral("[BRC] copyToClipboard: %1 (requested=%2 got=%3)")
            .arg(okc ? QStringLiteral("OK") : QStringLiteral("MISMATCH"))
            .arg(text.length()).arg(back.length());
    if (okc)
        return QStringLiteral("OK len=") + QString::number(text.length());
    return QStringLiteral("MISMATCH got=") + QString::number(back.length());
}

void Client::doFetch(Endpoint endpoint, const QString &path)
{
    qInfo().noquote() << QStringLiteral("[BRC] fetch %1 -> %2 (tokenLen=%3)")
                      .arg(endpoint).arg(m_serverUrl + path).arg(m_token.length());
    if (m_serverUrl.isEmpty()) {
        emitResult(endpoint, false, QString(), tr("No server configured"));
        return;
    }

    QNetworkRequest request(QUrl::fromUserInput(m_serverUrl + path));
    request.setRawHeader("Authorization", ("Bearer " + m_token).toUtf8());

    QNetworkReply *reply = m_manager->get(request);

    // Bounded wait: abort the reply if the bridge does not answer in time so
    // the finished handler below ALWAYS emits a result (see onPromptResult —
    // the UI clears "Sending…" on any result, ok or error).
    const int timeoutMs = BRC_GET_TIMEOUT_MS;
    QTimer *timer = new QTimer(this);
    timer->setSingleShot(true);
    QObject::connect(timer, &QTimer::timeout, this, [reply]() {
        if (reply && reply->isRunning())
            reply->abort();
    });

    QObject::connect(reply, &QNetworkReply::finished, this, [this, endpoint, reply, timer, timeoutMs]() {
        timer->stop();
        timer->deleteLater();
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const bool timedOut = (reply->error() == QNetworkReply::OperationCanceledError);
        const bool ok = reply->error() == QNetworkReply::NoError
                        && status >= 200 && status < 300;
        const QByteArray body = reply->readAll();

        QString error;
        if (!ok) {
            error = extractError(body);
            if (error.isEmpty() && timedOut)
                error = tr("Timed out after %1 s — the bridge is not answering. Check that it is running and can reach Bionic (its CDP port must be free).")
                          .arg(timeoutMs / 1000);
            if (error.isEmpty())
                error = reply->errorString();
            if (error.isEmpty())
                error = tr("HTTP %1").arg(status);
        }

        // NOTE: deliberately do NOT log the response body — it contains
        // session names / transcript content. (Error text is extracted and
        // shown to the UI separately.)
        qInfo().noquote() << QStringLiteral("[BRC] done %1 status=%2 err=%3 timedOut=%4")
                          .arg(endpoint).arg(status)
                          .arg(reply->errorString()).arg(timedOut);
        reply->deleteLater();
        emitResult(endpoint, ok, QString::fromUtf8(body), error);
    });
    timer->start(timeoutMs);
}

void Client::doPost(Endpoint endpoint, const QString &path, const QByteArray &body)
{
    qInfo().noquote() << QStringLiteral("[BRC] post %1 -> %2 (tokenLen=%3)")
                      .arg(endpoint).arg(m_serverUrl + path).arg(m_token.length());
    if (m_serverUrl.isEmpty()) {
        emitResult(endpoint, false, QString(), tr("No server configured"));
        return;
    }

    QNetworkRequest request(QUrl::fromUserInput(m_serverUrl + path));
    request.setRawHeader("Authorization", ("Bearer " + m_token).toUtf8());
    request.setHeader(QNetworkRequest::ContentTypeHeader, "application/json");

    QNetworkReply *reply = m_manager->post(request, body);

    // Bounded wait (see doFetch): a wedged bridge must never leave the UI in
    // "Sending…" forever.
    const int timeoutMs = BRC_POST_TIMEOUT_MS;
    QTimer *timer = new QTimer(this);
    timer->setSingleShot(true);
    QObject::connect(timer, &QTimer::timeout, this, [reply]() {
        if (reply && reply->isRunning())
            reply->abort();
    });

    QObject::connect(reply, &QNetworkReply::finished, this, [this, endpoint, reply, timer, timeoutMs]() {
        timer->stop();
        timer->deleteLater();
        const int status = reply->attribute(QNetworkRequest::HttpStatusCodeAttribute).toInt();
        const bool timedOut = (reply->error() == QNetworkReply::OperationCanceledError);
        const bool ok = reply->error() == QNetworkReply::NoError
                        && status >= 200 && status < 300;
        const QByteArray respBody = reply->readAll();
        QString error;
        if (!ok) {
            error = extractError(respBody);
            if (error.isEmpty() && timedOut)
                error = tr("Timed out after %1 s — the bridge is not answering. Check that it is running and can reach Bionic (its CDP port must be free).")
                          .arg(timeoutMs / 1000);
            if (error.isEmpty())
                error = reply->errorString();
            if (error.isEmpty())
                error = tr("HTTP %1").arg(status);
        }
        qInfo().noquote() << QStringLiteral("[BRC] done %1 status=%2 err=%3 timedOut=%4")
                          .arg(endpoint).arg(status)
                          .arg(reply->errorString()).arg(timedOut);
        reply->deleteLater();
        emitResult(endpoint, ok, QString::fromUtf8(respBody), error);
    });
    timer->start(timeoutMs);
}

QString Client::extractError(const QByteArray &body)
{
    QJsonParseError parseError;
    const QJsonDocument doc = QJsonDocument::fromJson(body, &parseError);
    if (doc.isNull() || !doc.isObject())
        return QString();
    return doc.object().value(QStringLiteral("error")).toString().trimmed();
}

void Client::emitResult(Endpoint endpoint, bool ok, const QString &json, const QString &error)
{
    switch (endpoint) {
    case Projects:
        emit projectsResult(ok, json, error);
        break;
    case Sessions:
        emit sessionsResult(ok, json, error);
        break;
    case Transcript:
        emit transcriptResult(ok, json, error);
        break;
    case Health:
        emit healthResult(ok, json, error);
        break;
    case Approve:
        emit approveResult(ok, json, error);
        break;
    case Prompt:
        emit promptResult(ok, json, error);
        break;
    }
}
