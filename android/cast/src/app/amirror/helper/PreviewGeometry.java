package app.amirror.helper;

final class PreviewGeometry {
    final float width;
    final float height;

    PreviewGeometry(int viewWidth, int viewHeight, int bufferWidth, int bufferHeight,
                    int sensorDegrees, int displayDegrees) {
        // SurfaceView rotates the rear-camera buffer to the display. Fit those oriented axes
        // with one scale so the whole frame is visible and square objects stay square.
        boolean swapsAxes = (sensorDegrees + displayDegrees) % 180 != 0;
        int orientedWidth = swapsAxes ? bufferHeight : bufferWidth;
        int orientedHeight = swapsAxes ? bufferWidth : bufferHeight;
        float scale = Math.min((float) viewWidth / orientedWidth, (float) viewHeight / orientedHeight);
        width = orientedWidth * scale;
        height = orientedHeight * scale;
    }
}
