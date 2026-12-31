package app.amirror.helper.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.shape.RoundedCornerShape
import com.spina.amirror.generated.AmirrorTokens

private val LightColors = lightColorScheme(
    primary = Color(AmirrorTokens.LightColors.accent),
    onPrimary = Color(AmirrorTokens.LightColors.onAccent),
    primaryContainer = Color(0xFFDBE4FF),
    onPrimaryContainer = Color(0xFF001849),
    secondary = Color(0xFF4F5D75),
    onSecondary = Color(0xFFFFFFFF),
    secondaryContainer = Color(0xFFD9E3F8),
    onSecondaryContainer = Color(0xFF0E1C31),
    tertiary = Color(0xFF0E7490),
    onTertiary = Color(0xFFFFFFFF),
    tertiaryContainer = Color(0xFFCFFAFE),
    onTertiaryContainer = Color(0xFF083344),
    error = Color(AmirrorTokens.LightColors.danger),
    onError = Color(0xFFFFFFFF),
    errorContainer = Color(0xFFFFDAD6),
    onErrorContainer = Color(0xFF410002),
    background = Color(AmirrorTokens.LightColors.background),
    onBackground = Color(AmirrorTokens.LightColors.foreground),
    surface = Color(AmirrorTokens.LightColors.surface),
    onSurface = Color(AmirrorTokens.LightColors.foreground),
    surfaceVariant = Color(0xFFE1E2EC),
    onSurfaceVariant = Color(AmirrorTokens.LightColors.foregroundSecondary),
    surfaceContainerLowest = Color(AmirrorTokens.LightColors.surfaceElevated),
    surfaceContainerLow = Color(0xFFF4F5FA),
    surfaceContainer = Color(0xFFEEF0F6),
    surfaceContainerHigh = Color(0xFFE8EAF2),
    surfaceContainerHighest = Color(0xFFE2E4EC),
    outline = Color(0xFF74777F),
    outlineVariant = Color(AmirrorTokens.LightColors.border),
)

private val DarkColors = darkColorScheme(
    primary = Color(AmirrorTokens.DarkColors.accent),
    onPrimary = Color(AmirrorTokens.DarkColors.onAccent),
    primaryContainer = Color(0xFF003FA5),
    onPrimaryContainer = Color(0xFFDBE4FF),
    secondary = Color(0xFFBDC7DC),
    onSecondary = Color(0xFF263143),
    secondaryContainer = Color(0xFF3C475B),
    onSecondaryContainer = Color(0xFFD9E3F8),
    tertiary = Color(0xFF67E8F9),
    onTertiary = Color(0xFF00363F),
    tertiaryContainer = Color(0xFF004F5B),
    onTertiaryContainer = Color(0xFFCFFAFE),
    error = Color(AmirrorTokens.DarkColors.danger),
    onError = Color(0xFF690005),
    errorContainer = Color(0xFF93000A),
    onErrorContainer = Color(0xFFFFDAD6),
    background = Color(AmirrorTokens.DarkColors.background),
    onBackground = Color(AmirrorTokens.DarkColors.foreground),
    surface = Color(AmirrorTokens.DarkColors.surface),
    onSurface = Color(AmirrorTokens.DarkColors.foreground),
    surfaceVariant = Color(0xFF44474F),
    onSurfaceVariant = Color(AmirrorTokens.DarkColors.foregroundSecondary),
    surfaceContainerLowest = Color(AmirrorTokens.DarkColors.background),
    surfaceContainerLow = Color(0xFF191C22),
    surfaceContainer = Color(0xFF1D2026),
    surfaceContainerHigh = Color(AmirrorTokens.DarkColors.surfaceElevated),
    surfaceContainerHighest = Color(0xFF33353C),
    outline = Color(0xFF8E9099),
    outlineVariant = Color(AmirrorTokens.DarkColors.border),
)

object AmirrorSpacing {
    val xs = AmirrorTokens.Space.xs.dp
    val sm = AmirrorTokens.Space.sm.dp
    val md = AmirrorTokens.Space.md.dp
    val lg = AmirrorTokens.Space.lg.dp
    val xl = AmirrorTokens.Space.xl.dp
    val xxl = AmirrorTokens.Space.xxl.dp
}

private val AmirrorShapes = Shapes(
    extraSmall = RoundedCornerShape(AmirrorTokens.Radius.sm.dp),
    small = RoundedCornerShape(AmirrorTokens.Radius.md.dp),
    medium = RoundedCornerShape(AmirrorTokens.Radius.lg.dp),
    large = RoundedCornerShape(AmirrorTokens.Space.xxl.dp),
    extraLarge = RoundedCornerShape(28.dp),
)

@Composable
fun AmirrorTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    dynamicColor: Boolean = true,
    content: @Composable () -> Unit,
) {
    val context = LocalContext.current
    val colorScheme = when {
        dynamicColor && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> {
            if (darkTheme) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        }
        darkTheme -> DarkColors
        else -> LightColors
    }

    MaterialTheme(
        colorScheme = colorScheme,
        shapes = AmirrorShapes,
        typography = Typography(),
        content = content,
    )
}
