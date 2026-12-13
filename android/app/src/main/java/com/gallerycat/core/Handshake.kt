package com.gallerycat.core

/**
 * 握手（协议第 5 节）。两端都在 AUTH_OK 之后、发/收第一个业务帧之前启用加密。
 * 注意：AUTH_OK 本身是明文，服务端发送完才切换，客户端收到后才切换。
 */
object Handshake {

    data class Result(val peer: PeerInfo, val c2sKey: ByteArray, val s2cKey: ByteArray)

    fun client(
        session: FrameSession,
        selfId: ByteArray,
        selfName: String,
        pin: String
    ): Result {
        val hello = BodyWriter()
            .u16(Proto.VERSION)
            .raw(selfId)
            .str(selfName)
            .bytes()
        session.send(Proto.F_HELLO, hello)

        val ch = session.recv()
        if (ch.type == Proto.F_AUTH_FAIL) throw AuthException("对端拒绝: " + parseFail(ch.body))
        if (ch.type != Proto.F_CHALLENGE) throw ProtocolException("期望 CHALLENGE，收到 0x${ch.type.toString(16)}")

        val cr = BodyReader(ch.body)
        val salt = cr.raw(16)
        val serverNonce = cr.raw(16)
        val serverId = cr.raw(16)
        val serverName = cr.str()

        val clientNonce = Crypto.randomBytes(16)
        val base = Crypto.pbkdf2(pin, salt)
        val proof = Crypto.hmac(
            base,
            Crypto.concat(
                Proto.LABEL_AUTH.toByteArray(Charsets.UTF_8),
                serverNonce,
                clientNonce,
                selfId
            )
        )

        session.send(
            Proto.F_AUTH,
            BodyWriter().raw(clientNonce).raw(proof).bytes()
        )

        val ok = session.recv()
        if (ok.type == Proto.F_AUTH_FAIL) throw AuthException("认证失败: " + parseFail(ok.body))
        if (ok.type != Proto.F_AUTH_OK) throw ProtocolException("期望 AUTH_OK，收到 0x${ok.type.toString(16)}")

        val keys = deriveKeys(base, clientNonce, serverNonce, selfId, serverId)
        session.enableEncryption(keys.first, keys.second, isClient = true)
        return Result(PeerInfo(serverId, serverName), keys.first, keys.second)
    }

    fun server(
        session: FrameSession,
        selfId: ByteArray,
        selfName: String,
        pin: String,
        attemptGuard: AttemptGuard? = null
    ): Result {
        val hello = session.recv()
        if (hello.type != Proto.F_HELLO) throw ProtocolException("期望 HELLO")

        val hr = BodyReader(hello.body)
        val ver = hr.u16()
        val clientId = hr.raw(16)
        val clientName = hr.str()

        if (ver != Proto.VERSION) {
            session.send(Proto.F_AUTH_FAIL, BodyWriter().u16(Proto.E_VER).str("协议版本不支持: $ver").bytes())
            throw AuthException("协议版本不支持")
        }
        attemptGuard?.let {
            if (it.isLocked(clientId)) {
                session.send(Proto.F_AUTH_FAIL, BodyWriter().u16(Proto.E_AUTH).str("尝试过于频繁").bytes())
                throw AuthException("设备已被临时锁定")
            }
        }

        val salt = Crypto.randomBytes(16)
        val serverNonce = Crypto.randomBytes(16)
        session.send(
            Proto.F_CHALLENGE,
            BodyWriter().raw(salt).raw(serverNonce).raw(selfId).str(selfName).bytes()
        )

        val auth = session.recv()
        if (auth.type != Proto.F_AUTH) throw ProtocolException("期望 AUTH")
        val ar = BodyReader(auth.body)
        val clientNonce = ar.raw(16)
        val proof = ar.raw(32)

        val base = Crypto.pbkdf2(pin, salt)
        val expect = Crypto.hmac(
            base,
            Crypto.concat(
                Proto.LABEL_AUTH.toByteArray(Charsets.UTF_8),
                serverNonce,
                clientNonce,
                clientId
            )
        )

        if (!Crypto.safeEquals(proof, expect)) {
            attemptGuard?.recordFailure(clientId)
            session.send(Proto.F_AUTH_FAIL, BodyWriter().u16(Proto.E_AUTH).str("配对码错误").bytes())
            throw AuthException("配对码错误")
        }
        attemptGuard?.recordSuccess(clientId)

        session.send(Proto.F_AUTH_OK, ByteArray(0))

        val keys = deriveKeys(base, clientNonce, serverNonce, clientId, selfId)
        session.enableEncryption(keys.first, keys.second, isClient = false)
        return Result(PeerInfo(clientId, clientName), keys.first, keys.second)
    }

    private fun deriveKeys(
        base: ByteArray,
        clientNonce: ByteArray,
        serverNonce: ByteArray,
        clientId: ByteArray,
        serverId: ByteArray
    ): Pair<ByteArray, ByteArray> {
        val salt = Crypto.concat(clientNonce, serverNonce)
        val c2s = Crypto.hkdf(
            base,
            salt,
            Crypto.concat(Proto.LABEL_C2S.toByteArray(Charsets.UTF_8), clientId, serverId),
            32
        )
        val s2c = Crypto.hkdf(
            base,
            salt,
            Crypto.concat(Proto.LABEL_S2C.toByteArray(Charsets.UTF_8), clientId, serverId),
            32
        )
        return Pair(c2s, s2c)
    }

    private fun parseFail(body: ByteArray): String {
        return runCatching {
            val r = BodyReader(body)
            val code = r.u16()
            "($code) " + runCatching { r.str() }.getOrDefault("")
        }.getOrDefault("未知错误")
    }
}

/** 简单的 PIN 爆破防护：同一设备 5 次失败锁 60 秒。 */
class AttemptGuard(
    private val maxFailures: Int = 5,
    private val lockMillis: Long = 60_000
) {
    private val failures = HashMap<String, Int>()
    private val lockedUntil = HashMap<String, Long>()

    @Synchronized
    fun isLocked(deviceId: ByteArray): Boolean {
        val key = deviceId.toHex()
        val until = lockedUntil[key] ?: return false
        return System.currentTimeMillis() < until
    }

    @Synchronized
    fun recordFailure(deviceId: ByteArray) {
        val key = deviceId.toHex()
        val n = (failures[key] ?: 0) + 1
        failures[key] = n
        if (n >= maxFailures) {
            lockedUntil[key] = System.currentTimeMillis() + lockMillis
            failures[key] = 0
        }
    }

    @Synchronized
    fun recordSuccess(deviceId: ByteArray) {
        val key = deviceId.toHex()
        failures.remove(key)
        lockedUntil.remove(key)
    }
}
