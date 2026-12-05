// Plain ES module LiveView hooks (no bundler, no colocated hooks).

export const Hooks = {
  ThemeSync: {
    mounted() {
      const theme = this.el.dataset.theme || "light";
      document.documentElement.setAttribute("data-theme", theme);
    },
    updated() {
      const theme = this.el.dataset.theme || "light";
      document.documentElement.setAttribute("data-theme", theme);
    },
  },

  KeyboardShortcuts: {
    mounted() {
      this._onKeyDown = (event) => {
        if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
          event.preventDefault();
          this.pushEvent("toggle_palette", {});
        } else if (event.key === "Escape") {
          this.pushEvent("close_palette", {});
        }
      };
      window.addEventListener("keydown", this._onKeyDown);
    },
    destroyed() {
      window.removeEventListener("keydown", this._onKeyDown);
    },
  },

  SplitPane: {
    mounted() {
      this._onKeyDown = (event) => {
        if (event.key === "ArrowLeft") {
          event.preventDefault();
          this.pushEvent("resize_split", { delta: -5 });
        } else if (event.key === "ArrowRight") {
          event.preventDefault();
          this.pushEvent("resize_split", { delta: 5 });
        }
      };
      this.el.addEventListener("keydown", this._onKeyDown);
    },
    destroyed() {
      this.el.removeEventListener("keydown", this._onKeyDown);
    },
  },

  VirtualList: {
    mounted() {
      const rowHeight = Number(this.el.dataset.rowHeight || 32);
      this._onScroll = () => {
        const offset = Math.floor(this.el.scrollTop / rowHeight);
        this.pushEvent("virtual_scroll", { offset });
      };
      this.el.addEventListener("scroll", this._onScroll, { passive: true });
    },
    destroyed() {
      this.el.removeEventListener("scroll", this._onScroll);
    },
  },

  CopyCode: {
    mounted() {
      this._onClick = async () => {
        const targetId = this.el.dataset.target;
        const target = targetId && document.getElementById(targetId);
        if (target && navigator.clipboard) {
          await navigator.clipboard.writeText(target.innerText);
        }
      };
      this.el.addEventListener("click", this._onClick);
    },
    destroyed() {
      this.el.removeEventListener("click", this._onClick);
    },
  },
};
