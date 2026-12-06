package app.amirror.helper;

final class PreviewGeometry {
    final float width;
    final float height;
    final int rotation;

    PreviewGeometry(int viewWidth, int viewHeight, int bufferWidth, int bufferHeight,
                    int sensorDegrees, int displayDegrees) {
        // Camera2 already rotates the TextureView's buffer into the display's natural axes.
        boolean sensorSwapsAxes = sensorDegrees % 180 != 0;
        float naturalWidth = sensorSwapsAxes ? bufferHeight : bufferWidth;
        float naturalHeight = sensorSwapsAxes ? bufferWidth : bufferHeight;
        boolean displaySwapsAxes = displayDegrees % 180 != 0;
        float scale = Math.max(viewWidth / (displaySwapsAxes ? naturalHeight : naturalWidth),
                viewHeight / (displaySwapsAxes ? naturalWidth : naturalHeight));
        width = naturalWidth * scale;
        height = naturalHeight * scale;
        rotation = -displayDegrees;
    }
}
