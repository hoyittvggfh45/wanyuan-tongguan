# R8 keep rules for the JNI contracts and the Flutter embedding.
#
# The bundled native libraries resolve Java symbols by NAME, so obfuscation
# breaks them at runtime with an UnsatisfiedLinkError -- the build still
# succeeds, which is why these keeps are written out explicitly rather than
# relying on the transitive consumer rules that androidx.annotation ships for
# @Keep. A JNI contract must not depend on an indirect dependency.
#
# The Rust core (libfqapi_core.so) has NO Java JNI surface: Flutter reaches it
# through flutter_rust_bridge over dart:ffi, so no keep rule is needed for it.

# --- libshortplay_crypto.so (native/android/jni_bridge.c) ----------------
# Exports Java_com_example_shortplay_CryptoNative_*. The package name is part
# of the exported symbol, so it must survive obfuscation.
-keep class com.example.shortplay.CryptoNative { *; }

# jni_bridge.c resolves these five static methods on the class handed to
# nativeInit() through GetStaticMethodID, i.e. by the literal strings
# "httpSize", "streamPrepare", "streamConnect", "streamRead", "streamClose".
# Renaming or changing any signature makes nativeInit fail with
# "HttpBridge does not implement the native streaming I/O contract".
-keep class com.example.shortplay.HttpBridge { *; }

# --- libhuoyi_quickjs.so (native/quickjs/quickjs_jni.c) ------------------
# quickjs_jni.c resolves these five static methods on QuickJSBridge
# through GetStaticMethodID, i.e. by the literal strings "fetch",
# "requestJson", "pdfaJson", "pdfhJson" and "pdJson" -- the same
# by-name JNI contract as HttpBridge above. The five methods are only
# ever called from native code, never from Java/Kotlin, so without a
# keep R8 renames or strips them in release builds (isMinifyEnabled)
# and plugin evaluation fails at runtime even though the build
# succeeds. The methods live on the Companion object, so keep both
# the outer class and the Companion class whole.
-keep class com.hongmeng.fanqie.QuickJSBridge { *; }
-keep class com.hongmeng.fanqie.QuickJSBridge$Companion { *; }

# --- generic JNI safety net ---------------------------------------------
# Keeps the class and method name of every native method, which is what the
# JNI naming convention depends on.
-keepclasseswithmembernames class * {
    native <methods>;
}

# --- Flutter plugins registered from MainActivity ------------------------
# These are referenced directly so R8 keeps them alive, but their channel
# handlers are wired at runtime. Keeping the names makes stack traces and
# channel diagnostics readable after obfuscation.
-keep class com.hongmeng.fanqie.MainActivity { *; }
-keep class com.hongmeng.fanqie.NativePlayerPlugin { *; }
-keep class com.hongmeng.fanqie.ReaderDevicePlugin { *; }
-keep class com.hongmeng.fanqie.NativeVideoOutput { *; }
-keep class com.hongmeng.fanqie.ReaderBrightnessSession { *; }

# --- VPM UI 模块宿主 + 热补丁 dex 入口（2026-12-23 MusicBox 适配） -------
# com.fongmi.vodplus.module.** 是外部模块 dex 按名引用的契约接口，
# 改名/裁剪即模块加载失败；Entry 由 HotPatchStore.loadDexPlugins
# 按类名字符串 loadClass（整包后 parent-first 用包内版），
# VpmModuleHost 与其内部类同理保名，堆栈与通道诊断也可读。
-keep class com.fongmi.vodplus.module.** { *; }
# catvod Spider 是外部模块/jar 按原名引用的基类（MusicK 的
# CrawlerEngine.create 返回它）：不保名被 R8 改名即真机
# Failed to resolve return type，模块打不开（2026-12-23 定根）。
-keep class com.github.catvod.crawler.Spider { *; }
-keep class com.hongmeng.hotpatch.Entry { *; }
-keep class com.hongmeng.hotpatch.VpmModuleHost { *; }
-keep class com.hongmeng.hotpatch.VpmModuleHost$* { *; }

# --- Flutter embedding ---------------------------------------------------
# The embedding is reached from the generated registrant and from native code
# in libflutter.so; keep it whole, as the Flutter release guidance advises.
-keep class io.flutter.app.** { *; }
-keep class io.flutter.embedding.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }

# shared_preferences and package:jni resolve Kotlin coroutine types by name.
-keep interface kotlin.coroutines.Continuation { *; }
-keep class kotlin.coroutines.intrinsics.CoroutineSingletons { *; }
-keep class kotlin.coroutines.intrinsics.IntrinsicsKt* { *; }
-keep class kotlin.Result { *; }
-keep class kotlin.Result$Failure { *; }
-keep class kotlin.Unit { *; }
-keep class kotlin.jvm.internal.DefaultConstructorMarker { *; }

# --- optional Play Core integration -------------------------------------
# Flutter's PlayStoreDeferredComponentManager references the Play Core split
# install API, which is only on the classpath when the app opts into deferred
# components. This app ships a single APK and declares none, so the code path
# is unreachable and the references are safe to silence. Without this, R8 fails
# the build with "Missing classes detected" listing 11
# com.google.android.play.core.* types.
-dontwarn com.google.android.play.core.**

# --- attributes ----------------------------------------------------------
# Signature/annotations are needed by reflection in the AndroidX and Media3
# stack; EnclosingMethod/InnerClasses keep Kotlin lambdas and nested types
# consistent in crash reports.
-keepattributes Signature, InnerClasses, EnclosingMethod, *Annotation*
