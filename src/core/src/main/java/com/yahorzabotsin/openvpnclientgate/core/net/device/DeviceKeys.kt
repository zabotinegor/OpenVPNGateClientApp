package com.yahorzabotsin.openvpnclientgate.core.net.device

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec

interface DeviceKeys {
    /** Creates an EC P-256 key bound to [challenge] and returns its certificate chain, leaf first. */
    fun create(alias: String, challenge: ByteArray): List<ByteArray>

    /** DER encoded SHA256withECDSA signature. */
    fun sign(alias: String, data: ByteArray): ByteArray

    fun delete(alias: String)

    fun exists(alias: String): Boolean
}

class AndroidKeystoreDeviceKeys : DeviceKeys {

    override fun create(alias: String, challenge: ByteArray): List<ByteArray> {
        val generator = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, PROVIDER)
        generator.initialize(
            KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .setAttestationChallenge(challenge)
                .build()
        )
        generator.generateKeyPair()
        return keyStore().getCertificateChain(alias)?.map { it.encoded }.orEmpty()
    }

    override fun sign(alias: String, data: ByteArray): ByteArray {
        val key = keyStore().getKey(alias, null) as PrivateKey
        return Signature.getInstance("SHA256withECDSA").run {
            initSign(key)
            update(data)
            sign()
        }
    }

    override fun delete(alias: String) {
        keyStore().deleteEntry(alias)
    }

    override fun exists(alias: String): Boolean = keyStore().containsAlias(alias)

    private fun keyStore(): KeyStore = KeyStore.getInstance(PROVIDER).apply { load(null) }

    private companion object {
        const val PROVIDER = "AndroidKeyStore"
    }
}
