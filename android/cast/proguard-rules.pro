# Keep Android components declared in AndroidManifest.xml and ZXing QR decoder.
-keep class app.amirror.helper.MainActivity { *; }
-keep class app.amirror.helper.ScannerActivity { *; }
-keep class app.amirror.helper.CastService { *; }
-keep class app.amirror.helper.ControlService { *; }
-dontwarn com.google.zxing.**
