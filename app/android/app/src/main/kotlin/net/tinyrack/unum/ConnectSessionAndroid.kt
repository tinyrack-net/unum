package net.tinyrack.unum

import android.content.Context
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

internal fun openConnectSessionStore(context: Context): ConnectSessionStore {
    check(Build.VERSION.SDK_INT >= 29)
    return ConnectSessionStore(checkNotNull(context.noBackupFilesDir), AndroidConnectSessionKeys())
}

private class AndroidConnectSessionKeys : ConnectSessionKeys {
    private val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    override fun create(alias: String): SecretKey {
        check(!store.containsAlias(alias))
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(256)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setRandomizedEncryptionRequired(true)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(spec)
            generateKey()
        }
    }

    override fun existing(alias: String) = store.getKey(alias, null) as? SecretKey

    override fun delete(alias: String) {
        if (store.containsAlias(alias)) store.deleteEntry(alias)
        check(!store.containsAlias(alias))
    }
}
