
### Install

1. Unzip the download and move AnyMount to your Applications folder.
2. The app is not notarized by Apple, so macOS blocks it at first. Allow it in Terminal:
   ```sh
   xattr -dr com.apple.quarantine /Applications/AnyMount.app
   ```
3. Open AnyMount. It appears in the menu bar.

To use the `anymount` command as well:

```sh
sudo mkdir -p /usr/local/bin
sudo ln -sf /Applications/AnyMount.app/Contents/Helpers/anymount /usr/local/bin/anymount
```

### Terms

Free to use under the MIT License. It comes "as is", without warranty of any
kind: you use it at your own risk, and the author is not liable for lost data,
damaged disks or any other loss. Please read the
[full terms](https://github.com/irshadelevision/any-mount#license-and-disclaimer).
