package com.simbridge.app.ui

import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.simbridge.app.service.SimBridgeService
import com.simbridge.app.util.HuaweiHelper

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            MaterialTheme(colorScheme = lightColorScheme()) {
                CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Rtl) {
                    Surface(modifier = Modifier.fillMaxSize()) {
                        SimBridgeScreen()
                    }
                }
            }
        }
    }
}

@Composable
fun SimBridgeScreen() {
    val context = LocalContext.current
    val state by SimBridgeService.state.collectAsState()
    var missingPerms by remember { mutableStateOf(HuaweiHelper.missingPermissions(context)) }
    var batteryIgnored by remember { mutableStateOf(HuaweiHelper.isBatteryOptimizationIgnored(context)) }

    val permLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        missingPerms = HuaweiHelper.missingPermissions(context)
        if (missingPerms.isEmpty()) {
            SimBridgeService.start(context)
        }
    }

    LaunchedEffect(Unit) {
        missingPerms = HuaweiHelper.missingPermissions(context)
        batteryIgnored = HuaweiHelper.isBatteryOptimizationIgnored(context)
        if (missingPerms.isEmpty()) {
            SimBridgeService.start(context)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .verticalScroll(rememberScrollState())
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        Text(
            text = "SimBridge — پل سیم‌کارت به آیفون",
            style = MaterialTheme.typography.headlineSmall,
            fontWeight = FontWeight.Bold
        )
        Text(
            text = "دستگاه: ${Build.MANUFACTURER} ${Build.MODEL} (Android ${Build.VERSION.RELEASE})",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )

        // Status Card
        Card(
            modifier = Modifier.fillMaxWidth(),
            colors = CardDefaults.cardColors(
                containerColor = when {
                    state.isEncrypted -> MaterialTheme.colorScheme.primaryContainer
                    state.isRunning -> MaterialTheme.colorScheme.secondaryContainer
                    else -> MaterialTheme.colorScheme.surfaceVariant
                }
            )
        ) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = when {
                        state.isEncrypted -> "متصل و رمزنگاری‌شده (AES-256-GCM)"
                        state.isConnected -> "در حال احراز هویت با آیفون..."
                        state.isRunning -> "سرویس فعال — منتظر اسکن/اتصال آیفون"
                        else -> "سرویس متوقف"
                    },
                    fontWeight = FontWeight.SemiBold
                )
                Text(text = state.lastEvent, style = MaterialTheme.typography.bodyMedium)

                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        onClick = {
                            if (missingPerms.isNotEmpty()) {
                                permLauncher.launch(missingPerms.toTypedArray())
                            } else {
                                val btMgr = context.getSystemService(BluetoothManager::class.java)
                                if (btMgr?.adapter?.isEnabled == false) {
                                    context.startActivity(Intent(BluetoothAdapter.ACTION_REQUEST_ENABLE))
                                } else {
                                    SimBridgeService.start(context)
                                }
                            }
                        }
                    ) {
                        Text(if (state.isRunning) "راه‌اندازی مجدد" else "شروع پل")
                    }
                    if (state.isRunning) {
                        OutlinedButton(onClick = { SimBridgeService.stop(context) }) {
                            Text("توقف")
                        }
                    }
                }
            }
        }

        // QR Code Pairing Card
        if (state.pairingUri.isNotBlank()) {
            val qrBitmap = remember(state.pairingUri) { generateQrBitmap(state.pairingUri, 512) }
            Card(modifier = Modifier.fillMaxWidth()) {
                Column(
                    modifier = Modifier.padding(16.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    Text(
                        text = "کد QR جفت‌سازی با آیفون",
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Bold
                    )
                    Text(
                        text = "اپ SimBridge را روی آیفون باز کنید و این کد را اسکن کنید. کلید جلسه فقط بین دو گوشی شما می‌ماند.",
                        style = MaterialTheme.typography.bodySmall
                    )
                    if (qrBitmap != null) {
                        Image(
                            bitmap = qrBitmap.asImageBitmap(),
                            contentDescription = "Pairing QR",
                            modifier = Modifier
                                .size(220.dp)
                                .background(androidx.compose.ui.graphics.Color.White, RoundedCornerShape(12.dp))
                                .padding(8.dp)
                        )
                    }
                    OutlinedButton(onClick = { SimBridgeService.regeneratePairing(context) }) {
                        Text("ساخت کلید جفت‌سازی جدید (لغو قبلی)")
                    }
                }
            }
        }

        // Permissions Card
        Card(modifier = Modifier.fillMaxWidth()) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("مجوزهای سیستم", fontWeight = FontWeight.Bold)
                if (missingPerms.isEmpty()) {
                    Text("همه مجوزهای پیامک، تماس، مخاطبین و بلوتوث داده شده‌اند.", color = androidx.compose.ui.graphics.Color(0xFF1B5E20))
                } else {
                    Text("تعداد ${missingPerms.size} مجوز باقی مانده است:")
                    Text(
                        missingPerms.joinToString("\n") { "• ${it.substringAfterLast('.')}" },
                        style = MaterialTheme.typography.bodySmall
                    )
                    Button(onClick = { permLauncher.launch(missingPerms.toTypedArray()) }) {
                        Text("اعطای مجوزها")
                    }
                }
            }
        }

        // Huawei EMUI Survival Card
        Card(
            modifier = Modifier.fillMaxWidth(),
            colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.tertiaryContainer)
        ) {
            Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("تنظیمات ضروری برای Huawei (EMUI 10/12)", fontWeight = FontWeight.Bold)
                Text(
                    "برای اینکه هواوی سرویس بلوتوث را در پس‌زمینه نبندد:\n" +
                        "۱. بهینه‌سازی باتری را برای SimBridge غیرفعال کنید.\n" +
                        "۲. در بخش App Launch، حالت خودکار را خاموش کرده و هر سه گزینه (Auto-launch / Secondary launch / Run in background) را روشن کنید.",
                    style = MaterialTheme.typography.bodySmall
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Button(
                        onClick = {
                            HuaweiHelper.openBatteryOptimizationSettings(context)
                            batteryIgnored = HuaweiHelper.isBatteryOptimizationIgnored(context)
                        },
                        colors = ButtonDefaults.buttonColors()
                    ) {
                        Text(if (batteryIgnored) "باتری: آزاد ✓" else "آزادسازی باتری")
                    }
                    OutlinedButton(onClick = { HuaweiHelper.openHuaweiAppLaunch(context) }) {
                        Text("تنظیمات App Launch")
                    }
                }
            }
        }

        Spacer(Modifier.height(16.dp))
    }
}

private fun generateQrBitmap(content: String, sizePx: Int): Bitmap? {
    return runCatching {
        val matrix = QRCodeWriter().encode(content, BarcodeFormat.QR_CODE, sizePx, sizePx)
        val bmp = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.RGB_565)
        for (x in 0 until sizePx) {
            for (y in 0 until sizePx) {
                bmp.setPixel(x, y, if (matrix[x, y]) Color.BLACK else Color.WHITE)
            }
        }
        bmp
    }.getOrNull()
}
