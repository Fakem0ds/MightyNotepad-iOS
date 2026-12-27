(function () {
  function call(name, args) {
    try {
      var payload = 'MNB:' + JSON.stringify([name].concat(args || []));
      var r = window.prompt(payload);
      return r === null || r === undefined ? '' : String(r);
    } catch (e) {
      return '';
    }
  }
  function make(prefix, names) {
    var o = {};
    for (var i = 0; i < names.length; i++) {
      (function (n) {
        o[n] = function () {
          return call(prefix + n, Array.prototype.slice.call(arguments));
        };
      })(names[i]);
    }
    return o;
  }
  var fsNames = [
    'pickFolder', 'takeSharedText', 'takeSharedFiles', 'shareTarget', 'takeQuickNote',
    'shareText', 'setSecureScreen', 'saveBackup', 'listBackups', 'readBackup',
    'clearFolder', 'backupFolder', 'saveAttachment', 'readAttachment', 'readAttachmentChunk',
    'notesRead', 'notesWrite', 'decodeAudioToPcm', 'startGifExtract', 'gifExtractProgress',
    'gifFrameChunk', 'cancelGifExtract', 'videoInfo', 'gifStill', 'videoStillGet',
    'videoStillStart', 'videoStillPoll', 'videoPreviewUrl', 'videoPreviewClear',
    'startVideoPreview', 'videoPreviewState', 'videoPreviewStop', 'videoFullscreen',
    'shareConverted', 'deleteAttachment', 'pdfPageCount', 'renderPdfPage', 'renderHtmlPages',
    'documentText', 'pickBackupFile', 'readPickedBackup', 'writeFileToFolder', 'saveFileOnce',
    'pickStoreFile', 'pickStoreFileFor', 'storePickedFile', 'hasAttachment', 'imageLinks',
    'startImageText', 'imageTextState', 'imageTextResult', 'imageTextStop', 'attachmentSize',
    'attachmentSealed', 'sealAttachment', 'unsealAttachment', 'lastPreviewInfo',
    'exportAttachment', 'exportAttachmentOnce', 'exportAttachmentRaw', 'exportAttachmentRawOnce',
    'attachmentHead', 'saveBackupZip', 'pickedBackupIsZip', 'restoreZipPicked',
    'restoreZipFromFolder', 'startBackupZip', 'backupZipState', 'cancelBackupZip',
    'cancelRestoreZip', 'startRestoreZipPicked', 'startRestoreZipFromFolder', 'restoreZipState',
    'takeRestoreZipNotes', 'restoreZipError', 'folderBackupKind', 'selfCheck',
    'checkSelfPermission', 'requestStoragePermission'
  ];
  window.MightyFS = make('', fsNames);
  window.MightyBio = make('bio.', ['hasFingerprint', 'authenticate', 'cancelUnlock', 'openSecuritySettings']);
})();
