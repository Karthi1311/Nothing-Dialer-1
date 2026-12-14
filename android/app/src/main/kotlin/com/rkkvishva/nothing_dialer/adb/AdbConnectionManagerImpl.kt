package com.rkkvishva.nothing_dialer.adb

import android.content.Context
import android.os.Build
import android.sun.security.x509.CertAndKeyGen
import android.sun.security.x509.X500Name
import android.util.Log
import io.github.muntashirakon.adb.AbsAdbConnectionManager
import org.conscrypt.Conscrypt
import java.io.ByteArrayInputStream
import java.io.File
import java.security.KeyFactory
import java.security.PrivateKey
import java.security.Security
import java.security.cert.Certificate
import java.security.cert.CertificateFactory
import java.security.spec.PKCS8EncodedKeySpec

/**
 * Local persistent RSA-2048 + self-signed X.509 certificate store and [AbsAdbConnectionManager]
 * for on-device Android 11+ Wireless Debugging (`adb pair` + `adb connect`) without external apps.
 */
internal class AdbConnectionManagerImpl private constructor(
    appContext: Context,
) : AbsAdbConnectionManager() {

    private val privateKeyValue: PrivateKey
    private val certificateValue: Certificate

    init {
        api = Build.VERSION.SDK_INT
        val creds = loadOrGenerateCredentials(appContext)
        privateKeyValue = creds.first
        certificateValue = creds.second
    }

    override fun getPrivateKey(): PrivateKey = privateKeyValue

    override fun getCertificate(): Certificate = certificateValue

    override fun getDeviceName(): String = "NothingDialer"

    companion object {
        private const val TAG = "AdbConnManager"
        private const val DIR_NAME = "adb"
        private const val KEY_FILE = "adb_key.pkcs8"
        private const val CERT_FILE = "adb_cert.der"

        @Volatile
        private var conscryptReady = false

        @Volatile
        private var instance: AdbConnectionManagerImpl? = null

        fun ensureConscrypt() {
            if (conscryptReady) return
            synchronized(this) {
                if (conscryptReady) return
                try {
                    val providers = Security.getProviders()
                    if (providers.isEmpty() || !Conscrypt.isConscrypt(providers[0])) {
                        Security.insertProviderAt(Conscrypt.newProvider(), 1)
                    }
                    conscryptReady = true
                } catch (t: Throwable) {
                    Log.w(TAG, "Failed inserting Conscrypt provider: ${t.message}")
                }
            }
        }

        fun getInstance(context: Context): AdbConnectionManagerImpl {
            ensureConscrypt()
            val existing = instance
            if (existing != null) return existing
            return synchronized(this) {
                instance ?: AdbConnectionManagerImpl(context.applicationContext).also {
                    instance = it
                }
            }
        }

        private fun loadOrGenerateCredentials(context: Context): Pair<PrivateKey, Certificate> {
            val dir = File(context.filesDir, DIR_NAME).apply { mkdirs() }
            val keyFile = File(dir, KEY_FILE)
            val certFile = File(dir, CERT_FILE)

            if (keyFile.exists() && certFile.exists()) {
                try {
                    val keyBytes = keyFile.readBytes()
                    val certBytes = certFile.readBytes()
                    val privKey = KeyFactory.getInstance("RSA")
                        .generatePrivate(PKCS8EncodedKeySpec(keyBytes))
                    val cert = CertificateFactory.getInstance("X.509")
                        .generateCertificate(ByteArrayInputStream(certBytes))
                    return privKey to cert
                } catch (t: Throwable) {
                    Log.w(TAG, "Regenerating corrupted ADB keypair: ${t.message}")
                }
            }

            val keyGen = CertAndKeyGen("RSA", "SHA256WithRSA")
            keyGen.generate(2048)
            val validitySeconds = 20L * 365L * 24L * 3600L
            val cert = keyGen.getSelfCertificate(X500Name("CN=NothingDialer"), validitySeconds)
            val privKey = keyGen.privateKey

            try {
                keyFile.writeBytes(privKey.encoded)
                certFile.writeBytes(cert.encoded)
            } catch (t: Throwable) {
                Log.w(TAG, "Could not persist ADB credentials: ${t.message}")
            }
            return privKey to cert
        }
    }
}
